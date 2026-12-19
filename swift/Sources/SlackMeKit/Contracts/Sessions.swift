// Coding-session sources and per-session work memory (plan §5, §11). Capture: agent B (`slackme-guard
// session-event`); reader, distill, records, retention: agent D; the hooks save op and the app: agent F.

/// What the owner typed in one turn of a coding session (chat-decisions.ts OwnerTurn, plus where it came from).
public struct OwnerTurn: Sendable, Equatable {
  /// ISO timestamp.
  public var at: String
  /// What the owner typed (pasted blocks and harness tags removed).
  public var text: String
  /// Tail of the assistant's preceding text ("" when the source has none).
  public var context: String
  /// The work project label (its folder under a project root).
  public var project: String
  /// The session source id ("claude", "codex", "agy").
  public var source: String
  /// Source-specific resume point (Claude: byte offset after this turn's transcript line).
  public var end: Int?
  public init(at: String, text: String, context: String, project: String, source: String, end: Int? = nil) {
    self.at = at
    self.text = text
    self.context = context
    self.project = project
    self.source = source
    self.end = end
  }
}

/// One session source. Its cursor is opaque JSON, stored per source in state/importers.json.
public protocol SessionSource: Sendable {
  var id: String { get }
  /// New owner turns under `roots` (project allowlist, prefix match) since `cursor`, and the next cursor.
  func discover(roots: [String], cursor: JSONValue?) async throws -> (turns: [OwnerTurn], cursor: JSONValue)
}

/// One line of state/claude-sessions.queue: a POINTER to a transcript, never content. Field names are exactly what the
/// global Claude Code hook writes today with
///   jq -c '{session_id, transcript_path, cwd, hook_event_name, reason, trigger, at: (now|floor)}'
/// (all seven keys, JSON null for what the event lacks: SessionEnd has `reason`, PreCompact has `trigger`), and what
/// chat-decisions.ts seedQueue writes: {transcript_path, cwd, hook_event_name: "Seed", at}. The TS reader uses an
/// entry only when transcript_path and cwd are both non-empty (latest entry per transcript wins).
public struct SessionPointer: Sendable, Equatable {
  /// "session_id" (absent in seed lines).
  public var sessionId: String?
  /// "transcript_path"
  public var transcriptPath: String
  /// "cwd"
  public var cwd: String
  /// "hook_event_name": "SessionEnd", "PreCompact", "Seed", …
  public var hookEventName: String?
  /// "reason" (SessionEnd).
  public var reason: String?
  /// "trigger" (PreCompact: "manual" | "auto").
  public var trigger: String?
  /// "at": unix SECONDS.
  public var at: Int?

  public init(sessionId: String?, transcriptPath: String, cwd: String, hookEventName: String?, reason: String? = nil, trigger: String? = nil, at: Int?) {
    self.sessionId = sessionId
    self.transcriptPath = transcriptPath
    self.cwd = cwd
    self.hookEventName = hookEventName
    self.reason = reason
    self.trigger = trigger
    self.at = at
  }

  /// A queue line as the TS reader takes it: nil unless transcript_path and cwd are non-empty strings.
  public init?(line: String) {
    guard let v = try? JSONParser.parse(line), case let .object(o) = v,
      let t = o["transcript_path"]?.stringValue, !t.isEmpty, let c = o["cwd"]?.stringValue, !c.isEmpty
    else { return nil }
    self.init(
      sessionId: o["session_id"]?.stringValue, transcriptPath: t, cwd: c, hookEventName: o["hook_event_name"]?.stringValue,
      reason: o["reason"]?.stringValue, trigger: o["trigger"]?.stringValue, at: o["at"]?.numberValue.map { Int($0) })
  }

  /// The hook's line: every key in jq's order, null where absent (one JSON line, no newline). jq writes non-ASCII raw
  /// like JSON.stringify; it escapes U+007F where JSON.stringify does not (irrelevant for real paths).
  public var queueLine: String {
    func v(_ s: String?) -> JSONValue { s.map { .string($0) } ?? .null }
    return JSONWriter.stringify([
      "session_id": v(sessionId), "transcript_path": .string(transcriptPath), "cwd": .string(cwd),
      "hook_event_name": v(hookEventName), "reason": v(reason), "trigger": v(trigger), "at": at.map { .number(Double($0)) } ?? .null,
    ])
  }
}

/// What one tool did in a session, as the distill excerpt shows it (`TOOLS: Edit a/b.ts ×3 ok · 2 errors`). Tool name
/// and, for Read/Edit/Write, the project-relative path only: never Bash strings, tool output or MCP arguments.
public struct ToolFact: Sendable, Equatable {
  public var tool: String
  public var path: String?
  public var ok: Int
  public var errors: Int
  public init(tool: String, path: String? = nil, ok: Int = 0, errors: Int = 0) {
    self.tool = tool
    self.path = path
    self.ok = ok
    self.errors = errors
  }
}

/// One session's work memory (plan §11.D), produced by the tool-less distill run with --json-schema and updated
/// incrementally (existing record + new excerpt → the full updated record).
public struct SessionRecord: Sendable, Equatable {
  public struct Decision: Sendable, Equatable {
    public var topic: String
    public var decision: String
    public var why: String
    public init(topic: String, decision: String, why: String) {
      self.topic = topic
      self.decision = decision
      self.why = why
    }
  }
  public struct Result: Sendable, Equatable {
    public var what: String
    public var evidence: String
    public init(what: String, evidence: String) {
      self.what = what
      self.evidence = evidence
    }
  }

  /// Caps (plan §11.D): items per list, and UTF-16 units per text field (the title included).
  public static let maxDecisions = 20
  public static let maxResults = 20
  public static let maxProcess = 15
  public static let maxOpen = 10
  public static let maxFieldChars = 200

  public var title: String
  public var decisions: [Decision]
  public var results: [Result]
  public var process: [String]
  public var open: [String]

  public init(title: String, decisions: [Decision] = [], results: [Result] = [], process: [String] = [], open: [String] = []) {
    self.title = title
    self.decisions = decisions
    self.results = results
    self.process = process
    self.open = open
  }

  /// Lenient: missing or mistyped parts read as empty (the schema-checked model output, or a stored record).
  public init(json: JSONValue) {
    let r = RecordReader(json)
    func objects(_ k: String) -> [RecordReader] { (r.o[k]?.arrayValue ?? []).map(RecordReader.init) }
    self.init(
      title: r.string("title"),
      decisions: objects("decisions").map { Decision(topic: $0.string("topic"), decision: $0.string("decision"), why: $0.string("why")) },
      results: objects("results").map { Result(what: $0.string("what"), evidence: $0.string("evidence")) },
      process: r.strings("process"), open: r.strings("open"))
  }

  public var json: JSONValue {
    [
      "title": .string(title),
      "decisions": .array(decisions.map { ["topic": .string($0.topic), "decision": .string($0.decision), "why": .string($0.why)] }),
      "results": .array(results.map { ["what": .string($0.what), "evidence": .string($0.evidence)] }),
      "process": .array(process.map { .string($0) }),
      "open": .array(open.map { .string($0) }),
    ]
  }

  /// Within the caps: the first N items of each list, every text field cut to maxFieldChars.
  public func capped() -> SessionRecord {
    func c(_ s: String) -> String { jsSlice(s, 0, SessionRecord.maxFieldChars) }
    return SessionRecord(
      title: c(title),
      decisions: decisions.prefix(SessionRecord.maxDecisions).map { Decision(topic: c($0.topic), decision: c($0.decision), why: c($0.why)) },
      results: results.prefix(SessionRecord.maxResults).map { Result(what: c($0.what), evidence: c($0.evidence)) },
      process: process.prefix(SessionRecord.maxProcess).map(c),
      open: open.prefix(SessionRecord.maxOpen).map(c))
  }

  /// The JSON schema for the distill run (--json-schema): the shape and the caps.
  public static var jsonSchema: JSONValue {
    func str() -> JSONValue { ["type": "string", "maxLength": .number(Double(maxFieldChars))] }
    func list(_ item: JSONValue, _ max: Int) -> JSONValue { ["type": "array", "items": item, "maxItems": .number(Double(max))] }
    func object(_ keys: [String]) -> JSONValue {
      var props = JSObject()
      for k in keys { props[k] = str() }
      return ["type": "object", "properties": .object(props), "required": .array(keys.map { .string($0) }), "additionalProperties": false]
    }
    return [
      "type": "object",
      "properties": [
        "title": str(),
        "decisions": list(object(["topic", "decision", "why"]), maxDecisions),
        "results": list(object(["what", "evidence"]), maxResults),
        "process": list(str(), maxProcess),
        "open": list(str(), maxOpen),
      ],
      "required": ["title", "decisions", "results", "process", "open"],
      "additionalProperties": false,
    ]
  }
}
