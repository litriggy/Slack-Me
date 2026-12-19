// chat-decisions.ts: the owner's decisions from his NEW Claude Code conversations → knowledge/owner-chat-decisions.md.
//
// A global hook (SessionEnd + PreCompact) appends one pointer line per session event to state/claude-sessions.queue:
// {session_id, transcript_path, cwd, …}, never content. Every `intervalMin`, this reads the queued transcripts of WORK
// projects only (config knowledge.chatDecisions.projects), only what was appended since the last pass, takes only what
// the owner typed himself (plus the assistant's preceding text as context), and asks a tool-less model for his decisions
// in the file's existing format. Side projects never match the allowlist, and every line still goes through the
// private-term/secret filter. State: state/chat-decisions.json {offsets, lastRunAt, since?}. This file and its state have
// exactly one writer: this engine (session memory never touches them).
import Foundation
import SlackMeKit

/// The pure parts of chat-decisions.ts: byte-identical to TS (vectors knowledge-chat).
public enum ChatDecisionText {
  public static let maxChunkTurns = 40
  public static let maxChunkChars = 24_000

  private static let reminders = JSRegex(#"<system-reminder>[\s\S]*?<\/system-reminder>"#, "g")
  private static let pasted = JSRegex(#"<pasted_content[^>]*>[\s\S]*?<\/pasted_content[^>]*>"#, "g")
  private static let wrappers = JSRegex(
    #"<(command-name|command-message|command-args|local-command-stdout|local-command-stderr|bash-input|bash-stdout|bash-stderr)>[\s\S]*?<\/\1>"#,
    "g")
  private static let notifications = JSRegex(#"<task-notification>[\s\S]*?<\/task-notification>"#, "g")
  private static let interrupted = JSRegex(#"^\[Request interrupted"#)
  private static let caveat = JSRegex("^Caveat:")
  static let line = JSRegex(#"^- \(\d{4}-\d{2}-\d{2} · [^)]+\) .+→.+$"#)

  /// cleanOwnerText: only the owner's own words — no harness notices, no pasted material, no command wrappers.
  public static func cleanOwnerText(_ t: String) -> String {
    var s = reminders.replace(t, with: "")
    s = pasted.replace(s, with: "[붙여넣은 내용]")
    s = wrappers.replace(s, with: "")
    s = notifications.replace(s, with: "")
    s = jsTrim(s)
    if s.isEmpty || jsStrictEquals(s, "[붙여넣은 내용]") { return "" }
    if interrupted.test(s) || caveat.test(s) || jsStartsWith(s, "This session is being continued from a previous conversation") { return "" }
    return jsSlice(s, 0, 1500)
  }

  /// `c?.type === t` for a content block.
  static func blockIs(_ c: JSONValue, _ t: String) -> Bool {
    if case let .object(o) = c, let ty = o["type"]?.stringValue { return jsStrictEquals(ty, t) }
    return false
  }

  /// The text blocks of a content array, `String(c.text)` each.
  static func texts(_ content: JSONValue?) -> [String]? {
    guard case let .array(blocks)? = content else { return nil }
    return blocks.filter { blockIs($0, "text") }.map { jsToString($0["text"]) }
  }

  /// `d.message?.content`.
  static func content(_ d: JSObject) -> JSONValue? {
    if case let .object(m)? = d["message"] { return m["content"] }
    return nil
  }

  /// ownerTurns: the owner's typed turns, each with the assistant's text before it (last 800 UTF-16 units). Throws
  /// where TS would: a line that is JSON `null` (TS reads `d.isSidechain` on it).
  public static func ownerTurns(_ lines: [Knowledge.Line], startContext: String = "", project: String = "") throws -> (
    turns: [OwnerTurn], context: String
  ) {
    var context = startContext
    var turns: [OwnerTurn] = []
    for line in lines {
      guard let d = try? JSONParser.parse(line.text) else { continue }
      if d.isNull { throw BotError("Cannot read properties of null (reading 'isSidechain')", name: "TypeError") }
      guard case let .object(o) = d else { continue }  // a primitive or an array: no type, skipped as TS does
      if jsTruthy(o["isSidechain"]) { continue }  // subagents
      let content = content(o)
      let type = o["type"]?.stringValue
      if type == "assistant" {
        let t = texts(content) ?? []
        if !t.isEmpty { context = t.joined(separator: "\n") }
        continue
      }
      if type != "user" || jsTruthy(o["isMeta"]) { continue }
      if jsTruthy(o["origin"]) {  // task notifications, peers, system
        guard case let .object(origin)? = o["origin"], let kind = origin["kind"]?.stringValue, jsStrictEquals(kind, "human") else { continue }
      }
      if case let .array(blocks)? = content, blocks.contains(where: { blockIs($0, "tool_result") }) { continue }
      let raw: String
      if case let .string(s)? = content { raw = s } else { raw = texts(content)?.joined(separator: "\n") ?? "" }
      let text = cleanOwnerText(raw)
      if text.isEmpty { continue }
      let at: String
      switch o["timestamp"] {
      case nil, .null?: at = ""
      case let v?: at = jsToString(v)
      }
      turns.append(OwnerTurn(at: at, text: text, context: jsSlice(context, -800), project: project, source: "claude", end: line.end))
    }
    return (turns, context)
  }

  /// acceptLines: only well-formed, new, clean lines (the extract format, egress-checked, 400 units max).
  public static func acceptLines(_ raw: String, existing: String, secrets: [String], terms: [String]) -> [String] {
    let have = Set(jsSplit(existing, "\n").map { JSKey(jsTrim($0)) })
    var out: [String] = []
    for l in jsSplit(raw, "\n").map(jsTrim) {
      if !line.test(l) || have.contains(JSKey(l)) || out.contains(where: { jsStrictEquals($0, l) }) { continue }
      if Egress.problem(l, secrets: secrets, privateTerms: terms) != nil { continue }
      out.append(jsSlice(l, 0, 400))
    }
    return out
  }

  /// The turns in chunks of at most 40 turns / 24,000 UTF-16 units (text + context).
  public static func chunks(_ turns: [OwnerTurn]) -> [[OwnerTurn]] {
    var out: [[OwnerTurn]] = []
    var cur: [OwnerTurn] = []
    var size = 0
    for t in turns {
      let n = jsLength(t.text) + jsLength(t.context)
      if !cur.isEmpty && (cur.count >= maxChunkTurns || size + n > maxChunkChars) {
        out.append(cur)
        cur = []
        size = 0
      }
      cur.append(t)
      size += n
    }
    if !cur.isEmpty { out.append(cur) }
    return out
  }

  /// localDate: YYYY-MM-DD in local time of an ISO timestamp ("" → now; unparsable → "NaN-NaN-NaN", as `new Date`).
  public static func localDate(_ iso: String, nowMs: Int, timeZone: TimeZone) -> String {
    let ms: Double? = iso.isEmpty ? Double(nowMs) : jsDateParseISO(iso, timeZone: timeZone)
    guard let ms, ms.isFinite, abs(ms) <= 8.64e15 else { return "NaN-NaN-NaN" }
    let p = jsLocalParts(Int(ms), timeZone: timeZone)
    return "\(p.year)-\(jsPadStart(String(p.month), 2, "0"))-\(jsPadStart(String(p.day), 2, "0"))"
  }

  /// The excerpts of one chunk: date, the assistant's context (whitespace collapsed, last 600), what the owner typed.
  public static func excerpts(_ turns: [OwnerTurn], nowMs: Int, timeZone: TimeZone) -> String {
    turns.map { t in
      "[\(localDate(t.at, nowMs: nowMs, timeZone: timeZone))]\nCONTEXT: \(jsSlice(Knowledge.collapse(t.context), -600))\nOWNER: \(t.text)"
    }.joined(separator: "\n\n")
  }

  /// The extract run's prompt (stdin): the file's last 80 lines and the excerpts.
  public static func prompt(existing: String, project: String, excerpts: String) -> String {
    "<existing>\n\(Knowledge.slice(jsSplit(existing, "\n"), -80).joined(separator: "\n"))\n</existing>\n<excerpts project=\"\(project)\">\n\(excerpts)\n</excerpts>"
  }

  /// `arr.slice(-x)` for a JS number x (NaN → 0, fractions truncated): previewTranscript's `.slice(-lastTurns)`.
  public static func lastTurns<T>(_ a: [T], _ x: Double) -> [T] {
    let rel = -x
    if rel.isNaN || rel == 0 { return a }
    if rel == -.infinity { return a }
    if rel == .infinity { return [] }
    let r = Int(rel.rounded(.towardZero))
    return Knowledge.slice(a, r)
  }
}

/// chat-decisions.ts with state.
@BotActor
public final class ChatDecisions {
  public let ctx: KnowledgeContext
  let text: any TextEngine
  let store: JsonStore
  private var running = false
  public static let maxChunksPerRun = 4

  public init(ctx: KnowledgeContext, text: any TextEngine) {
    self.ctx = ctx
    self.text = text
    store = JsonStore("chat-decisions.json", dir: ctx.paths.stateDir) { ["offsets": .object(JSObject()), "lastRunAt": 0] }
  }

  public var decisionsFile: String { JSPath.join(ctx.knowledgeDir, "owner-chat-decisions.md") }
  var queueFile: String { ctx.paths.claudeSessionsQueue }
  var projects: [String] { ctx.cfg.knowledge.chatDecisions?.projects ?? [] }

  func project(_ cwd: String, _ roots: [String]) -> String? { SessionProjects.workProject(cwd: cwd, roots: roots, home: ctx.home) }

  /// `st.read().since ?? (the decisions file's mtime, else now)`.
  func since() throws -> Double {
    if let s = store.read()["since"], !s.isNull { return jsToNumber(s) }
    return FS.exists(decisionsFile) ? try FS.stat(decisionsFile).mtimeMs : Double(ctx.clock.nowMs())
  }

  /// `s.since ??= since`.
  func keepSince(_ since: Double) throws {
    try store.update { v in
      var o = v.objectValue ?? JSObject()
      if o["since"] == nil || o["since"]!.isNull { o["since"] = .number(since) }
      v = .object(o)
    }
  }

  /// queuedTranscripts: transcript → cwd from the queue, the latest cwd winning and the first position kept (a JS Map);
  /// past 2,000 lines the queue is cut to its last 500 (offsets live in state).
  func queuedTranscripts() throws -> [(file: String, cwd: String)] {
    if !FS.exists(queueFile) { return [] }
    let lines = jsSplit(try FS.readText(queueFile), "\n").filter { !$0.isEmpty }
    var order: [JSKey] = []
    var cwds: [JSKey: (String, String)] = [:]
    for l in lines {
      guard let p = SessionPointer(line: l) else { continue }
      let k = JSKey(p.transcriptPath)
      if cwds[k] == nil { order.append(k) }
      cwds[k] = (p.transcriptPath, p.cwd)
    }
    if lines.count > 2000 { try FS.writeFile(queueFile, Knowledge.slice(lines, -500).joined(separator: "\n") + "\n") }
    return order.map { (cwds[$0]!.0, cwds[$0]!.1) }
  }

  /// The cwd of a transcript from its first lines (the first 256 KiB, 80 lines), "" when none.
  static func headCwd(_ file: String) throws -> String {
    let size = try FS.stat(file).size
    let head = String(decoding: try Knowledge.readRange(file, from: 0, count: min(size, 256 * 1024)), as: UTF8.self)
    var cwd = ""
    for l in Knowledge.slice(jsSplit(head, "\n"), 0, 80) {
      if let v = try? JSONParser.parse(l), case let .object(o) = v {
        switch o["cwd"] {
        case nil, .null?: cwd = ""
        case let c?: cwd = jsToString(c)
        }
      }
      if !cwd.isEmpty { break }
    }
    return cwd
  }

  /// seedQueue: the one-time catch-up — queues the allowlisted transcripts written since the bulk extraction (sessions
  /// that ended before the hook existed). `projectsDir` defaults to <home>/.claude/projects (the injected home).
  public func seedQueue(projectsDir: String? = nil) throws -> Int {
    let dir = projectsDir ?? ctx.claudeProjectsDir
    let roots = projects
    let since = try since()
    try keepSince(since)
    var n = 0
    for name in FS.exists(dir) ? try Knowledge.readdir(dir) : [] {
      let full = JSPath.join(dir, name)
      if !(try FS.stat(full).isDirectory) { continue }
      for f in try Knowledge.readdir(full) where jsEndsWith(f, ".jsonl") {
        let file = JSPath.join(full, f)
        if try FS.stat(file).mtimeMs < since { continue }
        let cwd = try Self.headCwd(file)
        if cwd.isEmpty || project(cwd, roots) == nil { continue }
        let at = (Double(ctx.clock.nowMs()) / 1000).rounded(.down)
        let line: JSONValue = ["transcript_path": .string(file), "cwd": .string(cwd), "hook_event_name": "Seed", "at": .number(at)]
        try FS.mkdirp(ctx.paths.stateDir, mode: 0o700)
        try FS.appendFile(queueFile, JSONWriter.stringify(line) + "\n", mode: 0o600)
        n += 1
      }
    }
    return n
  }

  /// previewTranscript (`chat-decisions-dry`): what would be added from one session, writing nothing.
  public func preview(file: String, cwd: String, lastTurns: Double = 40) async throws -> (project: String?, turns: Int, lines: [String]) {
    let c = ctx.cfg.knowledge.chatDecisions
    guard let project = project(cwd, c?.projects ?? []) else { return (nil, 0, []) }
    let turns = ChatDecisionText.lastTurns(try ChatDecisionText.ownerTurns(try Knowledge.readNewLines(file, offset: 0).lines).turns, lastTurns)
    let existing = FS.exists(decisionsFile) ? try FS.readText(decisionsFile) : ""
    let excerpts = ChatDecisionText.excerpts(turns, nowMs: ctx.clock.nowMs(), timeZone: ctx.timeZone)
    let r = try await text.run(
      TextRequest(
        prompt: ChatDecisionText.prompt(existing: existing, project: project, excerpts: excerpts),
        system: try ctx.persona.render(PromptTemplates.extract), model: c?.model ?? "sonnet", timeoutSec: 300))
    return (project, turns.count, ChatDecisionText.acceptLines(r.text, existing: existing, secrets: [], terms: ctx.privateTerms()))
  }

  /// maybeExtractChatDecisions: called from the poll loop; runs at most every intervalMin and never overlaps itself.
  /// Never throws (a failure is logged).
  public func maybeExtract(secrets: [String] = []) async {
    guard let c = ctx.cfg.knowledge.chatDecisions, !c.projects.isEmpty, !running else { return }
    if Double(ctx.clock.nowMs()) - jsToNumber(store.read()["lastRunAt"]) < Double(c.intervalMin * 60_000) { return }
    running = true
    defer { running = false }
    do {
      let first = try since()
      try store.update { v in
        var o = v.objectValue ?? JSObject()
        o["lastRunAt"] = .number(Double(ctx.clock.nowMs()))
        // First run: everything before the bulk extraction (the file's last write) is already in the file.
        if o["since"] == nil || o["since"]!.isNull { o["since"] = .number(first) }
        v = .object(o)
      }
      let since = store.read()["since"].map { jsToNumber($0) } ?? 0
      var budget = Self.maxChunksPerRun
      let system = try ctx.persona.render(PromptTemplates.extract)
      for (file, cwd) in try queuedTranscripts() {
        if budget <= 0 { break }
        guard let project = project(cwd, c.projects), FS.exists(file) else { continue }
        let offset = Int(jsToNumber(store.read()["offsets"]?[file] ?? .number(0)))
        let (lines, end) = try Knowledge.readNewLines(file, offset: offset)
        if lines.isEmpty { continue }
        let turns = try ChatDecisionText.ownerTurns(lines, project: project).turns.filter { t in
          t.at.isEmpty || (jsDateParseISO(t.at, timeZone: ctx.timeZone).map { $0 >= since } ?? false)
        }
        let parts = ChatDecisionText.chunks(turns)
        let todo = Knowledge.slice(parts, 0, budget)
        var added = 0
        for part in todo {
          let existing = FS.exists(decisionsFile) ? try FS.readText(decisionsFile) : ""
          let excerpts = ChatDecisionText.excerpts(part, nowMs: ctx.clock.nowMs(), timeZone: ctx.timeZone)
          let r = try await text.run(
            TextRequest(
              prompt: ChatDecisionText.prompt(existing: existing, project: project, excerpts: excerpts), system: system, model: c.model,
              timeoutSec: 300))
          let keep = ChatDecisionText.acceptLines(r.text, existing: existing, secrets: secrets, terms: ctx.privateTerms())
          if !keep.isEmpty {
            try FS.appendFile(decisionsFile, "\(jsEndsWith(existing, "\n") || existing.isEmpty ? "" : "\n")\(keep.joined(separator: "\n"))\n")
          }
          added += keep.count
          budget -= 1
          // Progress is saved per chunk, so a failure or a budget cut never re-reads what was already added.
          try setOffset(file, part[part.count - 1].end ?? end)
        }
        if todo.count == parts.count { try setOffset(file, end) }  // whole delta done
        Log.write(
          "owner", "Claude 대화에서 결정 \(added)개 추가 (\(project), 메시지 \(turns.count)개\(todo.count < parts.count ? ", 나머지는 다음 회차" : ""))")
      }
    } catch {
      Log.write("owner", "대화 결정 추출 실패:", jsSlice(jsMessage(error), 0, 200))
    }
  }

  func setOffset(_ file: String, _ upTo: Int) throws {
    try store.update { v in
      var o = v.objectValue ?? JSObject()
      var offsets = o["offsets"]?.objectValue ?? JSObject()
      offsets[file] = .number(Double(upTo))
      o["offsets"] = .object(offsets)
      v = .object(o)
    }
  }
}
