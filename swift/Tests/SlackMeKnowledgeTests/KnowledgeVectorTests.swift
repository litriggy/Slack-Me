// TS parity for agent D's ports: the vectors scripts/parity/knowledge-*.ts wrote by driving the real TS modules (owner.ts,
// knowledge.ts, history.ts, chat-decisions.ts) in a scratch tree, replayed here on the Swift ports in a scratch tree of
// our own. {state} {data} {home} stand for each side's directories; model runs are a FakeLLM replaying the TS stub's
// canned replies; git/gh are a stub runner replaying the TS stubs' output.
import Foundation
import SlackMeKnowledge
import SlackMeTesting
import Testing

private let FIXED_NOW = 1_768_446_245_678

/// {state} {data} {home} ↔ a world's directories (in that order, as the TS harness).
private struct Placeholders {
  let pairs: [(String, String)]
  init(_ w: KnowledgeFixture.World) { pairs = [("{state}", w.state), ("{data}", w.paths.dataRoot), ("{home}", w.home)] }
  func put(_ s: String) -> String { pairs.reduce(s) { jsSplit($0, $1.0).joined(separator: $1.1) } }
  func strip(_ s: String) -> String { pairs.reduce(s) { jsSplit($0, $1.1).joined(separator: $1.0) } }
  func strip(_ j: JSONValue) -> JSONValue {
    switch j {
    case let .string(s): return .string(strip(s))
    case let .array(a): return .array(a.map(strip))
    case let .object(o):
      var out = JSObject()
      for (k, v) in o { out[strip(k)] = strip(v) }
      return .object(out)
    default: return j
    }
  }
}

/// Replies in order; the last one answers any later call (the TS stub's reply files).
private final class Replies: @unchecked Sendable {
  private let lock = NSLock()
  private var list: [String]
  private var i = 0
  init(_ list: [String]) { self.list = list }
  func next() -> String {
    lock.lock()
    defer { lock.unlock() }
    guard !list.isEmpty else { return "" }
    let r = list[min(i, list.count - 1)]
    i += 1
    return r
  }
}

/// What a claude stub reply line means to runClaude: its `result` (a JSON result line), else the text itself.
private func replyText(_ s: String) -> String {
  if jsStartsWith(s, "{"), let v = try? JSONParser.parse(jsTrim(s)), let r = v["result"] { return jsToString(r) }
  return s
}

private func calls(_ w: KnowledgeFixture.World) -> JSONValue {
  .array(w.textRequests.map { ["prompt": .string($0.prompt), "system": .string($0.system), "model": .string($0.model)] })
}

private func textOrNull(_ f: String) -> JSONValue { (try? FS.readText(f)).map { .string($0) } ?? .null }

/// Every file under `dir` as {relative path: text}, sorted like the TS harness (UTF-16 order).
private func treeJSON(_ dir: String) -> JSONValue {
  var o = JSObject()
  for (p, t) in KnowledgeFixture.tree(dir).sorted(by: { jsCompare($0.path, $1.path) < 0 }) {
    o[jsSlice(p, jsLength(dir) + 1)] = .string(t)
  }
  return .object(o)
}

private func messages(_ v: JSONValue?) -> [OwnerMessage] {
  (v?.arrayValue ?? []).map { m in OwnerMessage(ts: jsToString(m["ts"]), channel: jsToString(m["channel"]), text: jsToString(m["text"]), link: jsToString(m["link"])) }
}

private func expectNoMismatch(_ bad: [VectorMismatch], _ what: String) {
  #expect(bad.isEmpty, "\(what): \(bad.count) mismatches\n\(bad.prefix(3).map(\.description).joined(separator: "\n"))")
}

private func world(_ terms: [String] = [], configure: (inout Config) -> Void = { _ in }) throws -> KnowledgeFixture.World {
  try KnowledgeFixture.World(nowMs: FIXED_NOW, env: terms.isEmpty ? [:] : ["PRIVATE_TERMS": terms.joined(separator: ",")], configure: configure)
}

private func strings(_ v: JSONValue?) -> [String] { (v?.arrayValue ?? []).map { jsToString($0) } }

// MARK: owner.ts

@Suite("knowledge vectors: owner")
struct OwnerVectorTests {
  @Test("voiceSamples: the whole pipeline (owner.ts)")
  func voiceSamples() throws {
    let bad = Vectors.check(try Vectors.load("knowledge-owner"), fn: "voiceSamples") { v in
      .strings(OwnerMemoryText.voiceSamples(messages(v["voice"]), n: Int(jsToNumber(v["n"])), seed: jsToNumber(v["seed"]), terms: strings(v["terms"])))
    }
    expectNoMismatch(bad, "voiceSamples")
  }

  @Test("ownerVoiceEligible against a posted.jsonl world (owner.ts)")
  func voiceEligible() throws {
    let vectors = try Vectors.load("knowledge-owner")
    let root = try TempDataRoot()
    defer { root.remove() }
    let worldLines = (vectors.first { $0.fn == "postedWorld" }?.output.arrayValue ?? []).map { JSONWriter.stringify($0) }
    try FS.writeFile(JSPath.join(root.paths.stateDir, "posted.jsonl"), worldLines.joined(separator: "\n") + "\n")
    let posted = PostedLog(stateDir: root.paths.stateDir, clock: FakeClock(FIXED_NOW))
    let bad = Vectors.check(vectors, fn: "voiceEligible") { v in
      let m = v["message"]!
      let msg = SlackMessage(channel: jsToString(m["channel"]), ts: m["ts"]?.stringValue ?? "", user: jsToString(m["user"]), text: jsToString(m["text"]))
      return .bool(OwnerMemoryText.voiceEligible(msg, owner: jsToString(v["owner"]), posted: posted))
    }
    expectNoMismatch(bad, "voiceEligible")
  }

  @Test("captureOwnerMessages: state/owner.json and owner-voice.md (owner.ts)") @BotActor
  func capture() throws {
    for v in try Vectors.load("knowledge-owner") where v.fn == "capture" {
      let w = try world(strings(v["terms"]))
      defer { w.remove() }
      let stateFile = JSPath.join(w.state, "owner.json")
      if let before = v["before"], !before.isNull { try FS.writeFile(stateFile, JSONWriter.stringify(before, indent: 2)) }
      w.service().owner.capture(messages(v["msgs"]))
      let out: JSONValue = ["state": textOrNull(stateFile), "voice": textOrNull(JSPath.join(w.knowledge, "owner-voice.md"))]
      #expect(Vectors.same(out, v.output), "\(v.location)\n expected \(jsSlice(JSONWriter.stringify(v.output), 0, 600))\n actual   \(jsSlice(JSONWriter.stringify(out), 0, 600))")
    }
  }

  @Test("maybeDistill: the run's prompt, owner-learned.md, the state (owner.ts)") @BotActor
  func distill() async throws {
    for v in try Vectors.load("knowledge-owner") where v.fn == "distill" {
      let w = try world(strings(v["terms"]))
      defer { w.remove() }
      let stateFile = JSPath.join(w.state, "owner.json")
      let learned = JSPath.join(w.knowledge, "owner-learned.md")
      try FS.writeFile(stateFile, JSONWriter.stringify(v["state"]!, indent: 2))
      try FS.mkdirp(w.knowledge)  // as in the TS run (capture made it); maybeDistill does not create it
      if let l = v["learned"]?.stringValue { try FS.writeFile(learned, l) }
      let reply = jsToString(v["reply"])
      w.llm.onText { _ in ModelOutput(text: reply) }
      try await w.service().owner.maybeDistill()
      let out: JSONValue = ["calls": calls(w), "learned": textOrNull(learned), "state": textOrNull(stateFile)]
      #expect(Vectors.same(out, v.output), "\(v.location)\n expected \(jsSlice(JSONWriter.stringify(v.output), 0, 900))\n actual   \(jsSlice(JSONWriter.stringify(out), 0, 900))")
    }
  }

  @Test("syncOwnerProfile: knowledge/owner-profile/ (owner.ts)") @BotActor
  func profile() throws {
    for v in try Vectors.load("knowledge-owner") where v.fn == "profile" {
      var w = try world()
      defer { w.remove() }
      let ph = Placeholders(w)
      let profileHome = JSPath.join(w.home, "parity-profile")
      let out = JSPath.join(w.knowledge, "owner-profile")
      try FS.mkdirp(profileHome)
      for (k, t) in v["files"]?.objectValue ?? JSObject() { try FS.writeFile(JSPath.join(profileHome, k), jsToString(t)) }
      for d in strings(v["dirs"]) { try FS.mkdirp(JSPath.join(profileHome, d)) }
      try FS.mkdirp(out)
      for (k, t) in v["before"]?.objectValue ?? JSObject() { try FS.writeFile(JSPath.join(out, k), jsToString(t)) }
      for d in strings(v["beforeDirs"]) { try FS.mkdirp(JSPath.join(out, d)) }
      w.ctx.cfg.knowledge.ownerProfileFiles = v["entries"]?.arrayValue.map { $0.map { jsToString($0) } }
      let result: JSONValue
      do {
        try w.service().owner.syncProfile()
        result = .null
      } catch {
        result = ["error": .string(jsMessage(error))]
      }
      let got = ph.strip(["result": result, "files": treeJSON(out)] as JSONValue)
      #expect(Vectors.same(got, v.output), "\(v.location)\n expected \(JSONWriter.stringify(v.output))\n actual   \(JSONWriter.stringify(got))")
    }
  }
}

// MARK: knowledge.ts

/// The TS digestOnce test double (scripts/parity/knowledge-digest.ts `io`).
private final class FakeHistory: ChannelHistoryReader, @unchecked Sendable {
  let history: JSONValue
  private let lock = NSLock()
  private(set) var asked: [JSONValue] = []
  init(_ history: JSONValue) { self.history = history }
  func channelSince(_ channel: String, oldest: String) async throws -> [ChannelHistoryMessage] {
    lock.withLock { asked.append(["channel": .string(channel), "oldest": .string(oldest)]) }
    return (history[channel]?.arrayValue ?? []).map { m in
      ChannelHistoryMessage(
        ts: jsToString(m["ts"]), user: jsToString(m["user"]), text: m["text"]?.stringValue, threadTs: m["thread_ts"]?.stringValue,
        botId: m["bot_id"]?.stringValue, subtype: m["subtype"]?.stringValue)
    }
  }
  func userName(_ user: String) async throws -> String { "이름-\(user)" }
  func humanize(_ text: String) async throws -> String { JSRegex("<@(U[A-Z0-9]+)>", "g").replace(text, with: "@$1") }
  func permalink(channel: String, ts: String, threadTs: String?) -> String {
    "https://example.slack.com/archives/\(channel)/p\(jsReplaceFirst(ts, ".", ""))\(threadTs.map { "?thread_ts=\($0)" } ?? "")"
  }
  func channelName(_ channel: String) async throws -> String { "#ch-\(channel)" }
}

@Suite("knowledge vectors: decision log")
struct DigestVectorTests {
  @Test("parseEntries / formatEntry / appendEntries / compact (knowledge.ts)")
  func pure() throws {
    let vectors = try Vectors.load("knowledge-digest")
    expectNoMismatch(Vectors.check(vectors, fn: "parseEntries") { v in .array(DecisionLogText.parseEntries(jsToString(v["raw"])).map(\.json)) }, "parseEntries")
    expectNoMismatch(
      Vectors.check(vectors, fn: "formatEntry") { v in
        let e = v["entry"]!
        return .string(
          DecisionLogText.formatEntry(
            DecisionEntry(kind: jsToString(e["kind"]), summary: jsToString(e["summary"]), ts: jsToString(e["ts"])), author: jsToString(v["author"]),
            channelName: jsToString(v["channelName"]), link: jsToString(v["link"])))
      }, "formatEntry")
    expectNoMismatch(
      Vectors.check(vectors, fn: "appendEntries") { v in
        var doc = jsToString(v["doc"])
        var docs: [String] = []
        for step in v["steps"]?.arrayValue ?? [] {
          let pair = step.arrayValue ?? []
          doc = DecisionLogText.appendEntries(doc, day: jsToString(pair.first), lines: strings(pair.count > 1 ? pair[1] : nil))
          docs.append(doc)
        }
        return .strings(docs)
      }, "appendEntries")
    expectNoMismatch(
      Vectors.check(vectors, fn: "compact") { v in
        var archived: [JSONValue] = []
        let doc = DecisionLogText.compact(jsToString(v["doc"]), maxBytes: Int(jsToNumber(v["maxBytes"]))) { m, t in archived.append([.string(m), .string(t)]) }
        return ["doc": .string(doc), "archived": .array(archived)]
      }, "compact")
  }

  @Test("digestMessages end to end: prompts, decisions.md, archive/ (knowledge.ts)") @BotActor
  func digest() async throws {
    for v in try Vectors.load("knowledge-digest") where v.fn == "digest" {
      let w = try world(strings(v["terms"])) { $0.knowledge.maxDecisionsKb = Int(jsToNumber(v["maxKb"])) }
      defer { w.remove() }
      let decisions = JSPath.join(w.knowledge, "decisions.md")
      if let d = v["doc"]?.stringValue {
        try FS.mkdirp(w.knowledge)
        try FS.writeFile(decisions, d)
      }
      let replies = Replies(strings(v["replies"]).map(replyText))
      w.llm.onText { _ in ModelOutput(text: replies.next()) }
      let items = (v["items"]?.arrayValue ?? []).map { m in
        DigestItem(ts: jsToString(m["ts"]), author: jsToString(m["author"]), text: jsToString(m["text"]), link: jsToString(m["link"]), replyTo: m["replyTo"]?.stringValue)
      }
      let added = try await w.service().digest(channelName: jsToString(v["name"]), items: items)
      let out: JSONValue = [
        "added": .number(Double(added)), "calls": calls(w), "doc": textOrNull(decisions), "archive": treeJSON(JSPath.join(w.knowledge, "archive")),
      ]
      #expect(Vectors.same(out, v.output), "\(v.location)\n expected \(jsSlice(JSONWriter.stringify(v.output), 0, 1200))\n actual   \(jsSlice(JSONWriter.stringify(out), 0, 1200))")
    }
  }

  @Test("digestOnce: cursors and what it digested (knowledge.ts)") @BotActor
  func digestOnce() async throws {
    for v in try Vectors.load("knowledge-digest") where v.fn == "digestOnce" {
      let w = try world()
      defer { w.remove() }
      let cursorFile = JSPath.join(w.state, "knowledge-cursor.json")
      if let c = v["cursor"], !c.isNull { try FS.writeFile(cursorFile, JSONWriter.stringify(c, indent: 2)) }
      w.llm.onText { _ in ModelOutput(text: #"[{"kind":"결정","summary":"릴리스는 금요일","ts":"1767000100.000100"}]"#) }
      let io = FakeHistory(v["history"]!)
      let added = try await w.service().decisions.digestOnce(io, backfillDays: 14)
      let out: JSONValue = [
        "added": .number(Double(added)), "asked": .array(io.asked), "calls": calls(w), "doc": textOrNull(JSPath.join(w.knowledge, "decisions.md")),
        "cursor": textOrNull(cursorFile),
      ]
      #expect(Vectors.same(out, v.output), "\(v.location)\n expected \(JSONWriter.stringify(v.output))\n actual   \(JSONWriter.stringify(out))")
    }
  }
}

// MARK: history.ts

@Suite("knowledge vectors: history")
struct HistoryVectorTests {
  @Test("exportHistory over several runs: git/gh argv, history/, owner-notes/, history.json (history.ts)") @BotActor
  func exportHistory() async throws {
    var w = try world()
    defer { w.remove() }
    let ph = Placeholders(w)
    let notesHome = JSPath.join(w.home, "parity-notes")
    let notesOut = JSPath.join(w.knowledge, "owner-notes")
    for v in try Vectors.load("knowledge-history") where v.fn == "exportHistory" {
      let runner = HistoryStubRunner()
      let head = jsToString(v["head"])
      let log = jsToString(v["log"])
      let prs = jsToString(v["prs"])
      let fails = v["ghFails"] == .bool(true)
      runner.on({ exe, args in exe == "git" && args.count > 2 && args[2] == "rev-parse" }, .success(head))
      runner.on({ exe, args in exe == "git" && args.count > 2 && args[2] == "log" }, .success(log))
      runner.on(
        { exe, _ in exe == "gh" },
        fails
          ? .failure(BotError("Command failed: gh \(HistoryExportText.prListArgs(slug: "example-org/example-repo").joined(separator: " "))\ngh: not logged in\n"))
          : .success(prs))
      FS.rm(notesHome, recursive: true)
      try FS.mkdirp(notesHome)
      for (k, t) in v["notes"]?.objectValue ?? JSObject() { try FS.writeFile(JSPath.join(notesHome, k), jsToString(t)) }
      for d in strings(v["noteDirs"]) { try FS.mkdirp(JSPath.join(notesHome, d)) }
      for s in strings(v["stale"]) {
        try FS.mkdirp(JSPath.dirname(JSPath.join(notesOut, s)))
        try FS.writeFile(JSPath.join(notesOut, s), "stale")
      }
      w.ctx.cfg.knowledge.teamAuthors = strings(v["authors"])
      w.ctx.cfg.knowledge.ownerNotesDirs = ["~/parity-notes", "~/parity-notes-missing"]
      w.ctx.cfg.knowledge.ownerProfileFiles = []
      let terms = strings(v["terms"])
      w.ctx.env = w.root.env(terms.isEmpty ? [:] : ["PRIVATE_TERMS": terms.joined(separator: ",")])
      try await w.service(runner: runner).exportHistory()
      func argv(_ exe: String) -> JSONValue { .array(runner.calls.filter { $0.exe == exe }.map { .strings($0.args) }) }
      let out = ph.strip(
        [
          "git": argv("git"), "gh": argv("gh"), "history": treeJSON(JSPath.join(w.knowledge, "history")), "notes": treeJSON(notesOut),
          "state": textOrNull(JSPath.join(w.state, "history.json")),
        ] as JSONValue)
      #expect(Vectors.same(out, v.output), "\(v.location) \(jsToString(v["name"]))\n expected \(jsSlice(JSONWriter.stringify(v.output), 0, 1500))\n actual   \(jsSlice(JSONWriter.stringify(out), 0, 1500))")
    }
  }
}

// MARK: chat-decisions.ts

@Suite("knowledge vectors: chat decisions")
struct ChatVectorTests {
  @Test("cleanOwnerText / ownerTurns / acceptLines (chat-decisions.ts)")
  func pure() throws {
    let vectors = try Vectors.load("knowledge-chat")
    expectNoMismatch(Vectors.check(vectors, fn: "cleanOwnerText") { v in .string(ChatDecisionText.cleanOwnerText(jsToString(v["t"]))) }, "cleanOwnerText")
    expectNoMismatch(
      Vectors.check(vectors, fn: "ownerTurns") { v in
        let lines = (v["lines"]?.arrayValue ?? []).map { Knowledge.Line(text: jsToString($0["text"]), end: Int(jsToNumber($0["end"]))) }
        let r = try ChatDecisionText.ownerTurns(lines, startContext: jsToString(v["startContext"]))
        return [
          "turns": .array(
            r.turns.map { ["at": .string($0.at), "text": .string($0.text), "context": .string($0.context), "end": .number(Double($0.end ?? 0))] }),
          "context": .string(r.context),
        ]
      }, "ownerTurns")
    expectNoMismatch(
      Vectors.check(vectors, fn: "acceptLines") { v in
        .strings(
          ChatDecisionText.acceptLines(jsToString(v["raw"]), existing: jsToString(v["existing"]), secrets: strings(v["secrets"]), terms: strings(v["terms"])))
      }, "acceptLines")
  }

  @Test("readNewLines: byte offsets, complete lines only (chat-decisions.ts)")
  func readNewLines() throws {
    let dir = try TempDataRoot.makeTempDir("slackme-lines-")
    defer { FS.rm(dir, recursive: true) }
    let f = JSPath.join(dir, "lines.jsonl")
    let bad = Vectors.check(try Vectors.load("knowledge-chat"), fn: "readNewLines") { v in
      try FS.writeFile(f, "")
      var out: [JSONValue] = []
      for c in strings(v["chunks"]) {
        try FS.appendFile(f, c)
        for o in (v["offsets"]?.arrayValue ?? []).map({ Int(jsToNumber($0)) }) {
          let r = try Knowledge.readNewLines(f, offset: o)
          out.append([
            "offset": .number(Double(o)), "lines": .array(r.lines.map { ["text": .string($0.text), "end": .number(Double($0.end))] }),
            "end": .number(Double(r.end)),
          ])
        }
      }
      return .array(out)
    }
    expectNoMismatch(bad, "readNewLines")
  }

  @Test("seedQueue over {home}/.claude/projects (chat-decisions.ts)") @BotActor
  func seedQueue() throws {
    for v in try Vectors.load("knowledge-chat") where v.fn == "seedQueue" {
      let w = try world { $0.knowledge.chatDecisions = .init(projects: strings(v["roots"]), intervalMin: 30, model: "sonnet") }
      defer { w.remove() }
      let ph = Placeholders(w)
      let projects = JSPath.join(w.home, ".claude", "projects")
      let stateFile = JSPath.join(w.state, "chat-decisions.json")
      if let s = v["since"], !s.isNull {
        try FS.writeFile(stateFile, JSONWriter.stringify(["offsets": .object(JSObject()), "lastRunAt": 0, "since": s], indent: 2))
      }
      func secs(_ ageMs: Double) -> Double { ((Double(FIXED_NOW) - ageMs) / 1000).rounded(.down) * 1000 }
      if let age = v["decisionsAgeMs"]?.numberValue {
        let d = JSPath.join(w.knowledge, "owner-chat-decisions.md")
        try FS.mkdirp(w.knowledge)
        try FS.writeFile(d, "- (2026-01-01 · work-example-repo) 기존 → 유지\n")
        KnowledgeFixture.setMtime(d, secs(age))
      }
      for f in v["files"]?.arrayValue ?? [] {
        let p = JSPath.join(projects, jsToString(f["dir"]), jsToString(f["name"]))
        try KnowledgeFixture.writeJSONL(p, strings(f["lines"]).map(ph.put))
        KnowledgeFixture.setMtime(p, secs(jsToNumber(f["ageMs"])))
      }
      for d in strings(v["extraDirs"]) { try FS.mkdirp(JSPath.join(projects, d)) }
      try FS.mkdirp(projects)
      try FS.writeFile(JSPath.join(projects, "stray-file.txt"), "x")
      let n = try w.service().chat.seedQueue(projectsDir: projects)
      let out = ph.strip(["n": .number(Double(n)), "queue": textOrNull(w.paths.claudeSessionsQueue), "state": textOrNull(stateFile)] as JSONValue)
      #expect(Vectors.same(out, v.output), "\(v.location)\n expected \(JSONWriter.stringify(v.output))\n actual   \(JSONWriter.stringify(out))")
    }
  }

  @Test("maybeExtractChatDecisions runs: prompts, owner-chat-decisions.md, state, queue (chat-decisions.ts)") @BotActor
  func extract() async throws {
    var w = try world()
    defer { w.remove() }
    let ph = Placeholders(w)
    let decisions = JSPath.join(w.knowledge, "owner-chat-decisions.md")
    let stateFile = JSPath.join(w.state, "chat-decisions.json")
    let transcripts = JSPath.join(w.paths.dataRoot, "parity-chat")
    try FS.mkdirp(transcripts)
    var seen = 0
    for v in try Vectors.load("knowledge-chat") where v.fn == "extract" {
      if let s = v["state"], !s.isNull {
        try FS.writeFile(stateFile, JSONWriter.stringify(s, indent: 2))
      } else if FS.exists(stateFile) {
        var o = try JSONParser.parse(try FS.readText(stateFile)).objectValue ?? JSObject()
        o["lastRunAt"] = 0
        try FS.writeFile(stateFile, JSONWriter.stringify(.object(o), indent: 2))
      }
      if let d = v["decisions"]?.stringValue {
        try FS.mkdirp(w.knowledge)
        try FS.writeFile(decisions, d)
        if let age = v["decisionsAgeMs"]?.numberValue { KnowledgeFixture.setMtime(decisions, ((Double(FIXED_NOW) - age) / 1000).rounded(.down) * 1000) }
      }
      try FS.writeFile(w.paths.claudeSessionsQueue, strings(v["queue"]).map { ph.put($0) + "\n" }.joined())
      for (name, lines) in v["transcripts"]?.objectValue ?? JSObject() {
        try FS.appendFile(JSPath.join(transcripts, name), strings(lines).map { ph.put($0) + "\n" }.joined())
      }
      let replies = Replies(strings(v["replies"]).map(replyText))
      let llm = FakeLLM()
      llm.onText { _ in ModelOutput(text: replies.next()) }
      w.ctx.cfg.knowledge.chatDecisions = .init(projects: strings(v["roots"]), intervalMin: 30, model: "opus")
      let terms = strings(v["terms"])
      w.ctx.env = w.root.env(terms.isEmpty ? [:] : ["PRIVATE_TERMS": terms.joined(separator: ",")])
      await ChatDecisions(ctx: w.ctx, text: llm).maybeExtract(secrets: strings(v["secrets"]))
      let got: JSONValue = .array(
        llm.calls.compactMap { if case let .text(r) = $0 { ["prompt": .string(r.prompt), "system": .string(r.system), "model": .string(r.model)] } else { nil } })
      let out = ph.strip(["calls": got, "decisions": textOrNull(decisions), "state": textOrNull(stateFile), "queue": textOrNull(w.paths.claudeSessionsQueue)] as JSONValue)
      #expect(Vectors.same(out, v.output), "\(v.location) \(jsToString(v["name"]))\n expected \(jsSlice(JSONWriter.stringify(v.output), 0, 1500))\n actual   \(jsSlice(JSONWriter.stringify(out), 0, 1500))")
      seen += 1
    }
    #expect(seen == 4)
  }

  @Test("the queue past 2,000 lines is cut to its last 500 (chat-decisions.ts)") @BotActor
  func queueTrim() async throws {
    for v in try Vectors.load("knowledge-chat") where v.fn == "queueTrim" {
      let w = try world { $0.knowledge.chatDecisions = .init(projects: ["~/work/example-repo"], intervalMin: 30, model: "sonnet") }
      defer { w.remove() }
      let ph = Placeholders(w)
      try FS.writeFile(JSPath.join(w.state, "chat-decisions.json"), JSONWriter.stringify(["offsets": .object(JSObject()), "lastRunAt": 0, "since": 0], indent: 2))
      let count = Int(jsToNumber(v["count"]))
      let lines = (0..<count).map { i in
        ph.put(
          JSONWriter.stringify([
            "session_id": "s", "transcript_path": .string("{data}/parity-chat/q\(i % 7).jsonl"), "cwd": "{home}/work/nope", "hook_event_name": "SessionEnd",
            "reason": "exit", "trigger": nil, "at": .number(Double(i)),
          ]))
      }
      try FS.writeFile(w.paths.claudeSessionsQueue, lines.joined(separator: "\n") + "\n")
      await w.service().chat.maybeExtract(secrets: [])
      let after = ph.strip(try FS.readText(w.paths.claudeSessionsQueue))
      let out: JSONValue = ["lines": .number(Double(jsSplit(after, "\n").count - 1)), "sha256": .string(sha256Hex(after)), "first": .string(jsSplit(after, "\n")[0])]
      #expect(Vectors.same(out, v.output), "\(v.location)\n expected \(JSONWriter.stringify(v.output))\n actual   \(JSONWriter.stringify(out))")
    }
  }

  @Test("previewTranscript (chat-decisions-dry) (chat-decisions.ts)") @BotActor
  func preview() async throws {
    for v in try Vectors.load("knowledge-chat") where v.fn == "preview" {
      let w = try world(strings(v["terms"])) { $0.knowledge.chatDecisions = .init(projects: ["~/work/example-repo"], intervalMin: 30, model: "sonnet") }
      defer { w.remove() }
      let ph = Placeholders(w)
      let f = JSPath.join(w.paths.dataRoot, "parity-chat", "preview.jsonl")
      try KnowledgeFixture.writeJSONL(f, strings(v["lines"]).map(ph.put))
      if let d = v["decisions"]?.stringValue {
        try FS.mkdirp(w.knowledge)
        try FS.writeFile(JSPath.join(w.knowledge, "owner-chat-decisions.md"), d)
      }
      let reply = jsToString(v["reply"])
      w.llm.onText { _ in ModelOutput(text: reply) }
      let r = try await w.service().chat.preview(file: f, cwd: ph.put(jsToString(v["cwd"])), lastTurns: jsToNumber(v["lastTurns"]))
      let out = ph.strip(["result": ["project": .optional(r.project), "turns": .number(Double(r.turns)), "lines": .strings(r.lines)], "calls": calls(w)] as JSONValue)
      #expect(Vectors.same(out, v.output), "\(v.location)\n expected \(jsSlice(JSONWriter.stringify(v.output), 0, 1200))\n actual   \(jsSlice(JSONWriter.stringify(out), 0, 1200))")
    }
  }
}
