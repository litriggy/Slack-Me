// slackme-test-stub — TEST SUPPORT ONLY (never shipped; release/build.sh copies slackme-bot, slackme-guard and
// slackme-save by name). Invented data only.
//
//   slackme-test-stub claude <world dir> <call dir>   the e2e tests' claude: the stub CLI (SlackMeTesting.StubCLI) has
//   slackme-test-stub gh <world dir> <call dir>       recorded the call in <call dir> (argv, stdin) and execs this;
//                                                     replies come from <world dir>/world.json. The claude model runs
//                                                     the REAL --settings hook command (slackme-guard) on a simulated
//                                                     tool call, as Claude Code would.
//   slackme-test-stub mcp <script.json>               a stdio MCP server (newline-delimited JSON-RPC 2.0) whose tools
//                                                     and answers the script names; every message it receives is
//                                                     appended to the script's `log` with this process's environment.
import Darwin
import Foundation
import SlackMeKit

let argv = CommandLine.arguments
guard argv.count >= 3 else {
  FileHandle.standardError.write(Data("usage: slackme-test-stub claude|gh <world> <call> | mcp <script.json>\n".utf8))
  exit(2)
}

func out(_ s: String) {
  FileHandle.standardOutput.write(Data(s.utf8))
}

func done(_ s: String, _ code: Int32 = 0) -> Never {
  out(s)
  exit(code)
}

func fail(_ which: String, _ why: String) -> Never {
  FileHandle.standardError.write(Data("stub \(which): \(why)\n".utf8))
  exit(99)
}

// MARK: mcp

/// The stub MCP server. Script keys:
///   protocolVersion  what initialize answers (default: the version asked for)
///   tools            tools/list's tools, as given
///   listError        tools/list answers this JSON-RPC error
///   listErrorIf      a file: tools/list fails (-32000) while it exists
///   exitOnInitialize exit without answering initialize
///   calls            tool name → {result | error | exit | sleep | echo | pingFirst}; in `result`, "{{key}}" in a string
///                    becomes the call's argument `key`
///   log              a file: one JSON line per message received ({"msg":…, "env":{…}, "pid":…})
func mcpServer(_ scriptFile: String) async -> Never {
  let script = (try? JSONParser.parse(try FS.readText(scriptFile))) ?? [:]
  let logFile = script["log"]?.stringValue
  let env = ProcessInfo.processInfo.environment
  func log(_ msg: JSONValue) {
    guard let logFile else { return }
    var e = JSObject()
    for k in env.keys.sorted() where k != "__CF_USER_TEXT_ENCODING" { e[k] = .string(env[k] ?? "") }
    let line = JSONWriter.stringify(["msg": msg, "env": .object(e), "pid": .number(Double(getpid()))]) + "\n"
    if let h = FileHandle(forWritingAtPath: logFile) {
      h.seekToEndOfFile()
      h.write(Data(line.utf8))
      try? h.close()
    } else {
      try? FS.writeFile(logFile, line)
    }
  }
  func send(_ v: JSONValue) { out(JSONWriter.stringify(v) + "\n") }
  func reply(_ id: JSONValue, _ result: JSONValue) { send(["jsonrpc": "2.0", "id": id, "result": result]) }
  func error(_ id: JSONValue, _ e: JSONValue) { send(["jsonrpc": "2.0", "id": id, "error": e]) }
  setvbuf(stdout, nil, _IONBF, 0)
  while let line = readLine(strippingNewline: true) {
    guard let msg = try? JSONParser.parse(line) else {
      log(["unparsed": .string(line)])
      continue
    }
    log(msg)
    let method = msg["method"]?.stringValue ?? ""
    guard let id = msg["id"].present else { continue }  // a notification (or a reply to our ping)
    switch method {
    case "initialize":
      if script["exitOnInitialize"] == .bool(true) { exit(3) }
      let asked = msg["params"]?["protocolVersion"]?.stringValue ?? ""
      reply(id, [
        "protocolVersion": script["protocolVersion"] ?? .string(asked), "capabilities": ["tools": [:]],
        "serverInfo": ["name": "slackme-test-stub", "version": "0"],
      ])
    case "tools/list":
      if let e = script["listError"].present {
        error(id, e)
      } else if let f = script["listErrorIf"]?.stringValue, FS.exists(f) {
        error(id, ["code": -32000, "message": "not now"])
      } else {
        reply(id, ["tools": script["tools"] ?? []])
      }
    case "tools/call":
      let name = msg["params"]?["name"]?.stringValue ?? ""
      let args = msg["params"]?["arguments"] ?? [:]
      let c = script["calls"]?[name] ?? [:]
      if c["pingFirst"] == .bool(true) {
        out("not json, ignored\n")
        send(["jsonrpc": "2.0", "method": "notifications/message", "params": ["level": "info", "data": "working"]])
        send(["jsonrpc": "2.0", "id": "s1", "method": "ping"])
        send(["jsonrpc": "2.0", "id": "s2", "method": "roots/list"])
        FileHandle.standardError.write(Data("stub mcp: pinged the client\n".utf8))
        for _ in 0..<2 {
          guard let l = readLine(strippingNewline: true) else { exit(0) }
          log((try? JSONParser.parse(l)) ?? ["unparsed": .string(l)])
        }
      }
      if let s = c["sleep"]?.numberValue { try? await Task.sleep(for: .milliseconds(Int(s * 1000))) }
      if let code = c["exit"]?.numberValue { exit(Int32(code)) }
      if let e = c["error"].present {
        error(id, e)
      } else if c["echo"] == .bool(true) {
        reply(id, ["content": [["type": "text", "text": .string(JSONWriter.stringify(args))]]])
      } else if let r = c["result"].present {
        reply(id, fill(r, args))
      } else {
        error(id, ["code": -32602, "message": .string("Unknown tool: \(name)")])
      }
    case "ping":
      reply(id, [:])
    default:
      error(id, ["code": -32601, "message": "Method not found"])
    }
  }
  exit(0)
}

/// "{{key}}" in every string of `v` → the argument `key` (as JS String() shows it).
func fill(_ v: JSONValue, _ args: JSONValue) -> JSONValue {
  switch v {
  case let .string(s):
    var out = s
    for k in args.objectValue?.keys ?? [] { out = jsReplaceAll(out, "{{\(k)}}", jsToString(args[k])) }
    return .string(out)
  case let .array(a): return .array(a.map { fill($0, args) })
  case let .object(o): return .object(JSObject(o.map { ($0.key, fill($0.value, args)) }))
  default: return v
  }
}

// MARK: claude and gh

let which = argv[1]
if which == "mcp" { await mcpServer(argv[2]) }
guard argv.count >= 4 else { fail(which, "usage") }
let worldDir = argv[2]
let call = argv[3]
let args: [String] = {
  let b = (try? FS.readFile(JSPath.join(call, "argv"))) ?? []
  var outArgs: [String] = []
  var cur: [UInt8] = []
  for x in b {
    if x == 0 {
      outArgs.append(String(decoding: cur, as: UTF8.self))
      cur = []
    } else {
      cur.append(x)
    }
  }
  return outArgs
}()
let stdin = (try? FS.readText(JSPath.join(call, "stdin"))) ?? ""
let W = (try? JSONParser.parse(try FS.readText(JSPath.join(worldDir, "world.json")))) ?? [:]
let n = Int(JSPath.basename(call)) ?? 0

func after(_ flag: String) -> String? {
  guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
  return args[i + 1]
}

func listAfter(_ flag: String) -> [String] {
  guard let i = args.firstIndex(of: flag) else { return [] }
  var list: [String] = []
  for a in args[(i + 1)...] {
    if a.hasPrefix("--") { break }
    list += jsSplit(a, ",")
  }
  return list
}

func result(_ text: String, _ extra: JSObject = [:]) -> Never {
  var o: JSObject = ["type": "result", "subtype": "success", "is_error": false, "result": .string(text), "total_cost_usd": 0.001, "duration_ms": 5]
  for (k, v) in extra { o[k] = v }
  done(JSONWriter.stringify(.object(o)) + "\n")
}

func link(_ ch: String, _ ts: String, _ thread: String?) -> String {
  "https://example.slack.com/archives/\(ch)/p\(jsReplaceFirst(ts, ".", ""))" + (thread.map { $0 != ts ? "?thread_ts=\($0)&cid=\(ch)" : "" } ?? "")
}

func shaped(_ m: JSONValue) -> JSONValue {
  let ts = m["ts"]?.stringValue ?? ""
  let thread = m["thread_ts"]?.stringValue
  return [
    "ts": .string(ts), "thread_ts": thread.map(JSONValue.string) ?? .null, "user": m["user"] ?? .null,
    "user_name": m["user_name"] ?? "", "text": m["text"] ?? .null, "permalink": .string(link(m["channel"]?.stringValue ?? "", ts, thread)),
  ]
}

/// The --settings hook command of `kind`, run as Claude Code would: /bin/sh -c, the event on stdin, this environment.
func runHook(_ event: JSONValue, kind: String = "PreToolUse") async -> Int32? {
  guard let s = after("--settings"), let settings = try? JSONParser.parse(s),
    let cmd = settings["hooks"]?[kind]?.arrayValue?.first?["hooks"]?.arrayValue?.first?["command"]?.stringValue
  else { fail("claude", "no \(kind) hook") }
  let r = try? await ProcessRunner.run(ProcessSpec(
    "/bin/sh", ["-c", cmd], environment: ProcessInfo.processInfo.environment, stdin: Array(JSONWriter.stringify(event).utf8), registry: nil))
  let code = r?.exitCode
  try? FS.writeFile(JSPath.join(call, "hook.code"), code.map { "\($0)" } ?? "null")
  try? FS.writeFile(JSPath.join(call, "hook.err"), r?.stderrText ?? "")
  return code
}

if which == "gh" {
  let a = args.joined(separator: " ")
  if args.count >= 2 && args[0] == "pr" && args[1] == "view" {
    done(JSONWriter.stringify(["state": "OPEN", "headRefOid": W["headSha"] ?? .null, "isDraft": false]) + "\n")
  }
  if a == "api user --jq .login" { done("owner-FAKE\n") }
  if args.first == "api" && args.contains("--paginate") { done("") }
  if args.first == "api" && after("-X") == "POST" {
    done(JSONWriter.stringify(["id": 1, "html_url": "https://github.com/example-org/example-repo/pull/7#pullrequestreview-1"]) + "\n")
  }
  if args.first == "api" && after("-X") == "DELETE" { done("") }
  fail("gh", "unexpected: \(a)")
}

guard which == "claude" else { fail(which, "unknown stub") }
if args.first == "--version" { done("\(W["version"]?.stringValue ?? "")\n") }
// The bot's boot login check (no token in the e2e .env): logged in unless the world says otherwise.
if args.starts(with: ["auth", "status"]) {
  let a = W["auth"].present ?? ["loggedIn": true, "authMethod": "claude.ai"]
  done(JSONWriter.stringify(a) + "\n", a["loggedIn"] == false ? 1 : 0)
}
if args.first == "stop" || args.first == "rm" { done("") }
if args.contains("--bg") {
  // The site publisher: what the PostToolUse site-result hook writes after a publish (the run itself is not modelled).
  guard let s = after("--settings"), let settings = try? JSONParser.parse(s),
    let post = settings["hooks"]?["PostToolUse"]?.arrayValue?.first?["hooks"]?.arrayValue?.first?["command"]?.stringValue,
    let file = JSRegex("'([^']*)'$").exec(post)?[1]
  else { fail("claude", "no site-result hook") }
  try? FS.writeFile(file, JSONWriter.stringify(["response": ["version": "v-FAKE", "read": "org"]]))
  done("publisher started · claude logs abcd1234\n")
}
let tools = listAfter("--allowedTools")
if tools.count == 1 && JSRegex(#"^Read(\(.*\))?$"#).test(tools[0]) {
  // S's hook canary: the model Reads the one file, so the PreToolUse hook (slackme-guard verify) runs and blocks.
  guard let file = JSRegex("read the file (.+?), then reply with one word").exec(stdin)?[1] else { fail("claude", "hook canary without a file") }
  _ = await runHook(["tool_name": "Read", "tool_input": ["file_path": .string(file)]])
  result("done")
}
func slack(_ t: String) -> Bool { tools.contains("mcp__claude_ai_Slack__\(t)") }
if slack("slack_send_message") {
  guard let channel = JSRegex(#"^channel_id: (\S+)$"#, "m").exec(stdin)?[1] else { fail("claude", "no channel") }
  let thread = JSRegex(#"^thread_ts: (\d+\.\d+)$"#, "m").exec(stdin)?[1]
  let a = jsIndexOf(stdin, "<<<MSG\n")
  let b = jsLastIndexOf(stdin, "\nMSG>>>")
  let message = jsSlice(stdin, a + 7, b)
  var input: JSObject = ["channel_id": .string(channel), "message": .string(message)]
  if let thread { input["thread_ts"] = .string(thread) }
  let code = await runHook(["tool_name": "mcp__claude_ai_Slack__slack_send_message", "tool_input": .object(input)])
  if code != 0 { result("The message was blocked by a PreToolUse hook.") }
  let ts = "1700009000.\(String(format: "%06d", n))"
  result(link(channel, ts, thread))
}
if slack("slack_add_reaction") {
  // The 🤖 run: the REAL --settings hook on the reaction the prompt names, as Claude Code would call it.
  guard let channel = JSRegex(#"^channel_id: (\S+)$"#, "m").exec(stdin)?[1], let ts = JSRegex(#"^message_ts: (\d+\.\d+)$"#, "m").exec(stdin)?[1],
    let emoji = JSRegex(#"^emoji: (\S+)$"#, "m").exec(stdin)?[1]
  else { fail("claude", "a reaction without channel_id, message_ts or emoji") }
  let input: JSObject = ["channel_id": .string(channel), "message_ts": .string(ts), "emoji": .string(emoji)]
  let code = await runHook(["tool_name": "mcp__claude_ai_Slack__slack_add_reaction", "tool_input": .object(input)])
  if code != 0 { result("The reaction was blocked by a PreToolUse hook.") }
  result("done")
}
if slack("slack_read_channel") && args.contains("--json-schema") {
  // `onboard channel`'s run (stream-json, structured output): the init line (no Slack tools when the world says
  // "slackConnected": false), then per listed id ("- C…" on stdin) the REAL --settings hook on a simulated
  // slack_read_channel, as Claude Code would; a read the hook lets through names the channel from the world's
  // "channelNames" ("" when it has none).
  let connected = W["slackConnected"] != .bool(false)
  out(JSONWriter.stringify(["type": "system", "subtype": "init", "tools": .array((["ToolSearch"] + (connected ? tools : [])).map { .string($0) })]) + "\n")
  var rows: [JSONValue] = []
  for id in JSRegex(#"^- ([A-Za-z0-9]+)$"#, "gm").allMatches(in: stdin).compactMap({ $0[1] }) {
    var name = ""
    if connected {
      let code = await runHook([
        "tool_name": "mcp__claude_ai_Slack__slack_read_channel", "tool_input": ["channel_id": .string(id), "limit": 1, "response_format": "concise"],
      ])
      if code == 0 { name = W["channelNames"]?[id]?.stringValue ?? "" }
    }
    rows.append(["id": .string(id), "name": .string(name), "via": name.isEmpty ? "none" : "read_channel"])
  }
  result("", ["structured_output": ["channels": .array(rows)]])
}
let msgs = W["messages"]?.arrayValue ?? []
if slack("slack_search_public_and_private") { result(JSONWriter.stringify(["messages": .array(msgs.map(shaped))])) }
if slack("slack_read_thread") {
  let t = JSRegex(#"message_ts "([^"]+)""#).exec(stdin)?[1] ?? ""
  result(JSONWriter.stringify(["messages": .array(msgs.filter { $0["ts"]?.stringValue == t || $0["thread_ts"]?.stringValue == t }.map(shaped))]))
}
if slack("slack_read_channel") {
  let ch = JSRegex(#"channel_id "([^"]+)""#).exec(stdin)?[1] ?? ""
  let lo = JSRegex(#"oldest "([^"]+)""#).exec(stdin)?[1]
  let hi = JSRegex(#"latest "([^"]+)""#).exec(stdin)?[1]
  let list = msgs.filter { m in
    guard m["channel"]?.stringValue == ch else { return false }
    guard let lo else { return true }
    let t = jsNumber(m["ts"]?.stringValue ?? "")
    return t >= jsNumber(lo) && t <= (hi.map(jsNumber) ?? .nan)
  }
  result(JSONWriter.stringify(["messages": .array(list.map(shaped))]))
}
if slack("slack_get_reactions") {
  let t = JSRegex(#"message_ts "([^"]+)""#).exec(stdin)?[1] ?? ""
  result(JSONWriter.stringify(["reactions": W["reactions"]?[t] ?? []]))
}
if tools.contains(where: { $0.hasPrefix("mcp__claude_ai_") }) { fail("claude", "unexpected tools \(tools.joined(separator: ","))") }
if args.first != "-p" { fail("claude", "unexpected: \(args.joined(separator: " "))") }
// Model runs, keyed by the last [[X1]] marker in the prompt: the scope gate, the router, then the answer.
let mark = JSRegex(#"\[\[([A-Z][0-9]+)\]\]"#, "g").allMatches(in: stdin).last?[1] ?? ""
let trimmed = jsTrimEnd(stdin)
if trimmed.hasSuffix("Classify the latest message.") { result(W["scopes"]?[mark]?.stringValue ?? "in_scope") }
if trimmed.hasSuffix("Route the latest message.") {
  result(W["routes"]?[mark]?.stringValue ?? JSONWriter.stringify(["route": "quick", "to": "owner"]))
}
if args.contains("--json-schema") { result("", ["structured_output": [:]]) }
result(W["answers"]?[mark]?.stringValue ?? "<skip/>")
