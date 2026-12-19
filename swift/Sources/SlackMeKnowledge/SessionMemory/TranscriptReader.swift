// Plan §11.C: the session-memory transcript reader. ALLOWLIST ONLY: each transcript line is projected into a small typed
// entry by reading named keys, and the parsed JSON is dropped right there — nothing else from the line is carried
// forward. Taken: user/assistant entries (never sidechains or isMeta), owner text (chat-decisions rules + cleanOwnerText),
// the assistant's last 800 characters, pr-link (prUrl, prNumber, prRepository), ai-title (aiTitle), gitBranch,
// timestamp, cwd, sessionId; tool facts = tool name, the project-relative path for Read/Edit/Write, ok/error from
// tool_result.is_error. Never: thinking blocks, tool inputs (Bash strings, MCP arguments), tool output, unknown entry
// types, any other key (credential-like or not). No git lookups. Only when the caller asks (`recaps`, the knowledge
// folder's switch): Claude Code's compaction summary (a user entry with isCompactSummary, its text a string) → one
// RECAP line, the summary's last 6,000 characters (Claude's words, not the owner's); without the switch that entry takes
// exactly today's path.
import Foundation
import SlackMeKit

/// The transcript format is internal to Claude Code and changes between versions. Every field name the reader relies on
/// is here, in one place. [verify] marks the names taken from the Anthropic Messages API shape (Claude Code stores API
/// messages in `message`) rather than from TS code or its tests; when one is absent the reader degrades (no path, no
/// error count), it never fails.
enum TranscriptFields {
  // Entries (chat-decisions.ts and its test; plan §11.C).
  static let type = "type"
  static let user = "user"
  static let assistant = "assistant"
  static let prLink = "pr-link"
  static let aiTitle = "ai-title"
  static let isSidechain = "isSidechain"
  static let isMeta = "isMeta"
  /// The compaction summary (keys of real transcripts, lead 2026-12-16): type user, isCompactSummary true, the summary
  /// in message.content as a string.
  static let isCompactSummary = "isCompactSummary"
  static let origin = "origin"
  static let originKind = "kind"
  static let human = "human"
  static let message = "message"
  static let content = "content"
  static let timestamp = "timestamp"
  static let cwd = "cwd"
  static let sessionId = "sessionId"
  static let gitBranch = "gitBranch"
  static let prUrl = "prUrl"
  static let prNumber = "prNumber"
  static let prRepository = "prRepository"
  static let aiTitleText = "aiTitle"
  // Content blocks.
  static let text = "text"
  static let toolResult = "tool_result"
  /// [verify] assistant tool calls: {type: "tool_use", id, name, input}.
  static let toolUse = "tool_use"
  static let toolUseID = "id"
  static let toolName = "name"
  static let toolInput = "input"
  /// [verify] Read/Edit/Write take the file in input.file_path.
  static let filePath = "file_path"
  /// [verify] results: {type: "tool_result", tool_use_id, is_error}.
  static let resultFor = "tool_use_id"
  static let isError = "is_error"
  /// The tools whose path is recorded (project-relative only).
  static let pathTools: Set<String> = ["Read", "Edit", "Write"]
}

/// What the reader takes from a run of transcript lines, ready for the distill run.
public struct SessionExcerpt: Sendable, Equatable {
  /// `[time] OWNER: …`, `[time] ASSISTANT: …`, `TOOLS: …`, `PR: …`, `BRANCH: …` (and `[time] RECAP: …` with the recap
  /// switch), each with the transcript byte offset it is complete at. Lines are emitted in groups: a segment (BRANCH,
  /// TOOLS, PR, the last ASSISTANT text) all at once with the offset where the segment ends, then each OWNER (or RECAP)
  /// line with its own; so the offsets never decrease and everything
  /// before a group's offset is in that group or an earlier one. Resuming at the offset of a COMPLETE group loses nothing
  /// (the chunker never splits a group).
  public var lines: [Knowledge.Line] = []
  /// Lines whose entry type the reader knows (user, assistant, pr-link, ai-title), skipped ones included.
  public var recognised = 0
  /// Lines it does not know: other entry types, non-objects, broken JSON.
  public var unrecognised = 0
  public var sessionId: String?
  public var cwd: String?
  /// The last branch seen, and every distinct one in order (the caller keeps the last that passes its filter).
  public var gitBranch: String?
  public var branches: [String] = []
  public var aiTitle: String?
  public var prs: [String] = []
  /// First and last entry timestamps (ms).
  public var firstAt: Double?
  public var lastAt: Double?
  /// Every tool fact of these lines (the TOOLS lines show them per segment).
  public var tools: [ToolFact] = []
  public init() {}
}

public enum TranscriptReader {
  typealias F = TranscriptFields
  /// Bumped when the reader learns new entry shapes: transcripts it found unrecognised are read again. 2: compaction
  /// summaries (RECAP).
  public static let version = 2
  /// A RECAP line keeps the summary's last this many UTF-16 units (the pending work and next steps are at its end).
  public static let maxRecapChars = 6000

  /// One line, projected. Only these values leave `project(_:)`.
  enum Entry {
    case owner(String)
    /// Claude Code's compaction summary (only with the recap switch).
    case recap(String)
    case assistant(text: String?, tools: [(id: String?, tool: String, path: String?)])
    case results([(id: String?, isError: Bool)])
    case prLink(String?)
    case aiTitle(String?)
    /// A known entry with nothing to take (sidechain, isMeta, another origin, empty text).
    case skipped
  }

  struct Projected {
    var entry: Entry?
    var at: Double?
    var sessionId: String?
    var cwd: String?
    var gitBranch: String?
  }

  static func str(_ v: JSONValue?) -> String? {
    guard let s = v?.stringValue else { return nil }
    let t = jsTrim(s)
    return t.isEmpty ? nil : t
  }

  /// The project-relative form of a tool's file path, or nil (outside the project, empty, or not a string).
  static func projectPath(_ p: String?, root: String, cwd: String) -> String? {
    guard let p, !p.isEmpty else { return nil }
    let abs = JSPath.resolve([cwd, p], cwd: "/")
    let r = JSPath.resolve([root], cwd: "/")
    guard Knowledge.isUnder(abs, r), abs != r else { return nil }
    let rel = JSPath.relative(r, abs, cwd: "/")
    guard !rel.isEmpty, !jsStartsWith(rel, ".."), !JSPath.isAbsolute(rel) else { return nil }
    return jsSlice(Knowledge.collapse(rel), 0, 160)
  }

  /// A line → its entry; the JSON value never leaves this function. `recaps`: compaction summaries become `.recap`.
  static func project(_ text: String, root: String, cwd: String, timeZone: TimeZone, recaps: Bool = false) -> Projected? {
    guard let v = try? JSONParser.parse(text), case let .object(o) = v else { return nil }
    guard let type = o[F.type]?.stringValue,
      [F.user, F.assistant, F.prLink, F.aiTitle].contains(where: { jsStrictEquals($0, type) })
    else { return nil }
    var p = Projected()
    if jsTruthy(o[F.isSidechain]) {  // subagents: nothing from them, not even metadata
      p.entry = .skipped
      return p
    }
    p.at = str(o[F.timestamp]).flatMap { jsDateParseISO($0, timeZone: timeZone) }
    p.sessionId = str(o[F.sessionId])
    p.cwd = str(o[F.cwd])
    p.gitBranch = str(o[F.gitBranch])
    let content: JSONValue? = if case let .object(m)? = o[F.message] { m[F.content] } else { nil }
    switch type {
    case F.prLink:
      p.entry = .prLink(str(o[F.prUrl]))
    case F.aiTitle:
      p.entry = .aiTitle(str(o[F.aiTitleText]).map { jsSlice(Knowledge.collapse($0), 0, 200) })
    case F.assistant:
      var tools: [(String?, String, String?)] = []
      var texts: [String] = []
      if case let .array(blocks)? = content {
        for b in blocks {
          guard case let .object(c) = b, let bt = c[F.type]?.stringValue else { continue }
          if jsStrictEquals(bt, F.text) {
            if let t = c[F.text]?.stringValue { texts.append(t) }
          } else if jsStrictEquals(bt, F.toolUse), let name = str(c[F.toolName]) {
            let tool = jsSlice(Knowledge.collapse(name), 0, 64)
            var path: String?
            if F.pathTools.contains(tool), case let .object(input)? = c[F.toolInput] {
              path = projectPath(input[F.filePath]?.stringValue, root: root, cwd: p.cwd ?? cwd)
            }
            tools.append((c[F.toolUseID]?.stringValue, tool, path))
          }
          // thinking, redacted_thinking, images, anything else: never read
        }
      }
      let joined = texts.joined(separator: "\n")
      p.entry = .assistant(text: jsTrim(joined).isEmpty ? nil : joined, tools: tools)
    default:  // user
      // Only with the switch, and only the exact shape (isCompactSummary true, a string): anything else goes on below
      // exactly as without it. Never through cleanOwnerText (it drops summaries on purpose).
      if recaps, o[F.isCompactSummary] == .bool(true), case let .string(s)? = content {
        p.entry = jsTrim(s).isEmpty ? .skipped : .recap(s)
        return p
      }
      if jsTruthy(o[F.isMeta]) {
        p.entry = .skipped
        return p
      }
      if case let .array(blocks)? = content,
        blocks.contains(where: { ChatDecisionText.blockIs($0, F.toolResult) })
      {
        p.entry = .results(
          blocks.compactMap { b in
            guard ChatDecisionText.blockIs(b, F.toolResult), case let .object(c) = b else { return nil }
            return (c[F.resultFor]?.stringValue, c[F.isError] == .bool(true))
          })
        return p
      }
      if jsTruthy(o[F.origin]) {
        guard case let .object(origin)? = o[F.origin], let kind = origin[F.originKind]?.stringValue, jsStrictEquals(kind, F.human)
        else {
          p.entry = .skipped
          return p
        }
      }
      let raw: String
      if case let .string(s)? = content { raw = s } else { raw = ChatDecisionText.texts(content)?.joined(separator: "\n") ?? "" }
      let t = ChatDecisionText.cleanOwnerText(raw)
      p.entry = t.isEmpty ? .skipped : .owner(t)
    }
    return p
  }

  /// "[YYYY-MM-DD HH:MM]" in local time, "[?]" without a timestamp.
  static func stamp(_ ms: Double?, _ tz: TimeZone) -> String {
    guard let ms else { return "[?]" }
    let p = jsLocalParts(Int(ms), timeZone: tz)
    func z(_ n: Int) -> String { jsPadStart(String(n), 2, "0") }
    return "[\(p.year)-\(z(p.month))-\(z(p.day)) \(z(p.hours)):\(z(p.minutes))]"
  }

  /// `TOOLS: Edit a/b.ts ×3 ok · 2 errors, Bash ×4 ok` (at most 12 facts, then "+N more").
  public static func toolsLine(_ facts: [ToolFact]) -> String {
    let shown = facts.prefix(12).map { f in
      "\(f.tool)\(f.path.map { " \($0)" } ?? "") ×\(f.ok) ok" + (f.errors > 0 ? " · \(f.errors) errors" : "")
    }
    return "TOOLS: " + shown.joined(separator: ", ") + (facts.count > 12 ? ", +\(facts.count - 12) more" : "")
  }

  /// Reads one delta: `lines` from Knowledge.readNewLines and its `end`. `root` is the work project's root (tool paths
  /// are made relative to it), `cwd` the session's working directory. `recaps` (the knowledge folder's switch, off by
  /// default): compaction summaries become RECAP lines; off, the excerpt is exactly what it was before RECAP existed.
  public static func read(
    _ lines: [Knowledge.Line], end: Int, root: String, cwd: String, timeZone: TimeZone, recaps: Bool = false
  ) -> SessionExcerpt {
    var ex = SessionExcerpt()
    var out: [Knowledge.Line] = []
    var facts: [ToolFact] = []
    var factIndex: [JSKey: Int] = [:]  // tool + path → fact
    var byID: [JSKey: Int] = [:]  // tool_use id → fact
    var assistant: (at: Double?, text: String)?
    var branchLines: [String] = []
    var prLines: [String] = []
    var prevEnd = 0  // where the previous line ends: a segment flushed at an owner turn is complete there
    var allFacts: [ToolFact] = []

    /// Emits the pending segment as one group ending at `at`.
    func flush(_ at: Int) {
      for b in branchLines { out.append(Knowledge.Line(text: b, end: at)) }
      branchLines = []
      if !facts.isEmpty {
        out.append(Knowledge.Line(text: toolsLine(facts), end: at))
        allFacts += facts
        facts = []
        factIndex = [:]
        byID = [:]
      }
      for p in prLines { out.append(Knowledge.Line(text: p, end: at)) }
      prLines = []
      if let a = assistant {
        out.append(Knowledge.Line(text: "\(stamp(a.at, timeZone)) ASSISTANT: \(jsSlice(Knowledge.collapse(a.text), -800))", end: at))
        assistant = nil
      }
    }

    for line in lines {
      defer { prevEnd = line.end }
      guard let p = project(line.text, root: root, cwd: cwd, timeZone: timeZone, recaps: recaps), let entry = p.entry else {
        ex.unrecognised += 1
        continue
      }
      ex.recognised += 1
      if case .skipped = entry { continue }
      if let a = p.at {
        ex.firstAt = ex.firstAt.map { min($0, a) } ?? a
        ex.lastAt = ex.lastAt.map { max($0, a) } ?? a
      }
      if ex.sessionId == nil, let s = p.sessionId { ex.sessionId = s }
      if ex.cwd == nil, let c = p.cwd { ex.cwd = c }
      // A branch change joins the pending segment (flushed with it).
      if let b = p.gitBranch, !jsStrictEquals(b, ex.gitBranch ?? "") {
        ex.gitBranch = b
        if !ex.branches.contains(where: { jsStrictEquals($0, b) }) { ex.branches.append(b) }
        branchLines.append("BRANCH: \(jsSlice(Knowledge.collapse(b), 0, 100))")
      }
      switch entry {
      case let .assistant(text, tools):
        if let text { assistant = (p.at, text) }
        for t in tools {
          let k = JSKey("\(t.tool)\u{0}\(t.path ?? "")")
          let i: Int
          if let found = factIndex[k] {
            i = found
          } else {
            facts.append(ToolFact(tool: t.tool, path: t.path))
            i = facts.count - 1
            factIndex[k] = i
          }
          facts[i].ok += 1
          if let id = t.id { byID[JSKey(id)] = i }
        }
      case let .results(rs):
        for r in rs where r.isError {
          if let id = r.id, let i = byID[JSKey(id)], facts[i].ok > 0 {
            facts[i].ok -= 1
            facts[i].errors += 1
          }
        }
      case let .owner(text):
        flush(prevEnd)
        out.append(Knowledge.Line(text: "\(stamp(p.at, timeZone)) OWNER: \(Knowledge.collapse(text))", end: line.end))
      case let .recap(text):
        // Its own group, like an OWNER line: one line, the summary's end.
        flush(prevEnd)
        out.append(Knowledge.Line(text: "\(stamp(p.at, timeZone)) RECAP: \(jsSlice(jsTrim(Knowledge.collapse(text)), -maxRecapChars))", end: line.end))
      case let .prLink(url):
        if let url, jsStartsWith(url, "https://"), !Knowledge.ws.test(url), !ex.prs.contains(where: { jsStrictEquals($0, url) }) {
          let u = jsSlice(url, 0, 300)
          ex.prs.append(u)
          prLines.append("PR: \(u)")
        }
      case let .aiTitle(t):
        if let t { ex.aiTitle = t }
      case .skipped:
        break
      }
    }
    flush(end)
    ex.lines = out
    ex.tools = allFacts
    return ex
  }
}
