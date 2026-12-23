// mcpfetch.ts: what a connector read run returns — the model's JSON (extractJson), checked with the zod schemas
// (Msg, reactions) exactly as zod 4 reports problems, and the blockquote the Slack MCP puts around message text.
import SlackMeKit

/// zod's parse failure: name "ZodError", message = JSON.stringify(issues, null, 2) (health classifies it as parse).
public struct ZodError: JSErrorConvertible, CustomStringConvertible, Equatable {
  public let issues: [JSONValue]
  public init(issues: [JSONValue]) { self.issues = issues }
  public var jsName: String { "ZodError" }
  public var jsMessage: String { JSONWriter.stringify(.array(issues), indent: 2) }
  public var description: String { jsMessage }
}

/// One message as the read model reports it (mcpfetch.ts Msg after zod: defaults applied, unknown keys dropped).
struct MCPMessage: Sendable, Equatable {
  var ts: String
  /// nil = absent (undefined), .null, or a "<digits>.<digits>" string.
  var threadTs: JSONValue?
  var user: String
  var userName: String
  var text: String
  var permalink: String

  /// The thread_ts string when one was given (`m.thread_ts` truthy: the regex makes any string non-empty).
  var threadTsString: String? {
    if case let .string(s)? = threadTs { return s }
    return nil
  }
}

enum MCPParse {
  private static let tsPattern = JSRegex(#"^\d+\.\d+$"#)
  /// The regex as zod prints it (`String(re)`).
  private static let tsPatternText = #"/^\d+\.\d+$/"#
  private static let quoted = JSRegex(#"^\s*>"#)
  private static let quoteMark = JSRegex(#"^\s*> ?"#)

  /// The first "{" to the last "}" of the model's reply, parsed (V8's SyntaxError text on failure). The read model
  /// sometimes copies a message's raw newline or tab into a JSON string, and one such message failed a whole search
  /// tick ("Bad control character in string literal"): when the strict parse fails, the same text with every raw
  /// control character inside a string escaped is tried once; the strict error stands when that fails too.
  static func extractJson(_ s: String) throws -> JSONValue {
    let start = jsIndexOf(s, "{")
    let end = jsLastIndexOf(s, "}")
    if start < 0 || end < start { throw BotError("JSON 없음") }
    let body = jsSlice(s, start, end + 1)
    do {
      return try JSONParser.parse(body)
    } catch {
      let fixed = escapingControls(body)
      if fixed != body, let v = try? JSONParser.parse(fixed) { return v }
      throw error
    }
  }

  /// `s` with each raw U+0000–U+001F inside a JSON string literal escaped (\n, \r, \t, else \u00XX); the rest as is.
  static func escapingControls(_ s: String) -> String {
    var out = String.UnicodeScalarView()
    var inString = false
    var escaped = false
    for u in s.unicodeScalars {
      if !inString {
        if u == "\"" { inString = true }
        out.append(u)
      } else if escaped {
        escaped = false
        out.append(u)
      } else if u == "\\" {
        escaped = true
        out.append(u)
      } else if u == "\"" {
        inString = false
        out.append(u)
      } else if u.value < 0x20 {
        let named: [UInt32: String] = [0x0A: "\\n", 0x0D: "\\r", 0x09: "\\t"]
        let hex = String(u.value, radix: 16)
        out.append(contentsOf: (named[u.value] ?? "\\u" + String(repeating: "0", count: 4 - hex.count) + hex).unicodeScalars)
      } else {
        out.append(u)
      }
    }
    return String(out)
  }

  /// The Slack MCP prints message text as a blockquote ("> " on every line). Undo exactly that.
  static func unquote(_ text: String) -> String {
    let lines = jsSplit(text, "\n")
    let nonEmpty = lines.filter { jsLength(jsTrim($0)) > 0 }
    if nonEmpty.isEmpty || !nonEmpty.allSatisfy({ quoted.test($0) }) { return text }
    return lines.map { quoteMark.replace($0, with: "") }.joined(separator: "\n")
  }

  // MARK: zod (4.x messages)

  private static func invalidType(_ expected: String, _ received: JSONValue?, _ path: [JSONValue]) -> JSONValue {
    let r = received?.zodTypeName ?? "undefined"
    return .object(JSObject([
      ("expected", .string(expected)), ("code", "invalid_type"), ("path", .array(path)),
      ("message", .string("Invalid input: expected \(expected), received \(r)")),
    ]))
  }

  private static func regexIssue(_ path: [JSONValue]) -> JSONValue {
    .object(JSObject([
      ("origin", "string"), ("code", "invalid_format"), ("format", "regex"), ("pattern", .string(tsPatternText)), ("path", .array(path)),
      ("message", .string("Invalid string: must match pattern \(tsPatternText)")),
    ]))
  }

  /// z.string() (+ regex): the string, or nil with the issue recorded.
  private static func string(_ v: JSONValue?, _ path: [JSONValue], regex: Bool, _ issues: inout [JSONValue]) -> String? {
    guard case let .string(s)? = v else {
      issues.append(invalidType("string", v, path))
      return nil
    }
    if regex && !tsPattern.test(s) { issues.append(regexIssue(path)) }
    return s
  }

  /// z.string().default(""): undefined → "".
  private static func defaulted(_ v: JSONValue?, _ path: [JSONValue], _ issues: inout [JSONValue]) -> String {
    guard let v else { return "" }
    return string(v, path, regex: false, &issues) ?? ""
  }

  /// z.object({ messages: z.array(Msg) }).parse(v).messages
  static func messages(_ v: JSONValue) throws -> [MCPMessage] { try parseMessages(v, fromLink: false).messages }

  /// The same for a search, where an item's permalink is its identity (search takes the channel from the link and
  /// drops an item whose ts is not in it): a ts or thread_ts the model garbled is read from the item's own message link
  /// instead, and `recovered` counts those items. What the link cannot settle still fails the whole read (a message is
  /// never skipped, so no cursor moves past one), and its issue says what came, as a shape only. Other reads never do
  /// this: a link the model writes there may be another message's.
  static func searchMessages(_ v: JSONValue) throws -> (messages: [MCPMessage], recovered: Int) { try parseMessages(v, fromLink: true) }

  private static func parseMessages(_ v: JSONValue, fromLink: Bool) throws -> (messages: [MCPMessage], recovered: Int) {
    var issues: [JSONValue] = []
    var out: [MCPMessage] = []
    var recovered = 0
    guard case let .object(root) = v else { throw ZodError(issues: [invalidType("object", v, [])]) }
    guard case let .array(items)? = root["messages"] else {
      throw ZodError(issues: [invalidType("array", root["messages"], ["messages"])])
    }
    for (i, item) in items.enumerated() {
      let base: [JSONValue] = ["messages", .number(Double(i))]
      guard case let .object(o) = item else {
        issues.append(invalidType("object", item, base))
        continue
      }
      var link: String?
      if fromLink, case let .string(s)? = o["permalink"] { link = s }
      let linkTs = link.flatMap { Permalink.ts(fromLink: $0) }
      var fixed = false
      let ts: String?
      if let linkTs, !isTs(o["ts"]) {
        ts = linkTs
        fixed = true
      } else {
        let before = issues.count
        ts = string(o["ts"], base + ["ts"], regex: true, &issues)
        if fromLink, issues.count > before, case var .object(issue) = issues[before] {
          issue["received"] = .string(shape(o["ts"]))
          issue["permalink"] = .string(linkShape(o["permalink"]))
          issues[before] = .object(issue)
        }
      }
      var thread: JSONValue?
      switch o["thread_ts"] {
      case nil: thread = nil
      case .null?: thread = .null
      case let t?:
        if !isTs(t), let link, let linkTs, linkTs == ts {  // the link speaks only for its own message
          thread = Permalink.threadTs(fromLink: link, ts: linkTs).map { .string($0) }
          fixed = true
        } else {
          thread = string(t, base + ["thread_ts"], regex: true, &issues).map { .string($0) }
        }
      }
      let user = defaulted(o["user"], base + ["user"], &issues)
      let userName = defaulted(o["user_name"], base + ["user_name"], &issues)
      let text = defaulted(o["text"], base + ["text"], &issues)
      let permalink = defaulted(o["permalink"], base + ["permalink"], &issues)
      if let ts {
        out.append(MCPMessage(ts: ts, threadTs: thread, user: user, userName: userName, text: text, permalink: permalink))
        if fixed { recovered += 1 }
      }
    }
    if !issues.isEmpty { throw ZodError(issues: issues) }
    return (out, recovered)
  }

  private static func isTs(_ v: JSONValue?) -> Bool {
    if case let .string(s)? = v { return tsPattern.test(s) }
    return false
  }

  /// A value as the log may show it: its type, or for a string its length and shape (digits as 9, letters as a, the
  /// first 40 characters), so no message text reaches the log.
  static func shape(_ v: JSONValue?) -> String {
    guard let v else { return "undefined" }
    guard case let .string(s) = v else { return v.zodTypeName }
    let masked = String(s.prefix(40).map { c -> Character in c.isNumber ? "9" : c.isLetter ? "a" : c })
    return "string(\(s.count))" + (s.isEmpty ? "" : " \(masked)") + (s.count > 40 ? "…" : "")
  }

  /// What came as the permalink of an item whose ts could not be read from it.
  static func linkShape(_ v: JSONValue?) -> String {
    guard let v else { return "undefined" }
    guard case let .string(s) = v else { return v.zodTypeName }
    if s.isEmpty { return "empty" }
    return s.contains("/archives/") ? "archives link without /p<ts>" : "other text (\(s.count))"
  }

  /// z.object({ reactions: z.array(z.object({ name: z.string(), users: z.array(z.string()) })) }).parse(v).reactions
  static func reactions(_ v: JSONValue) throws -> [Reaction] {
    var issues: [JSONValue] = []
    var out: [Reaction] = []
    guard case let .object(root) = v else { throw ZodError(issues: [invalidType("object", v, [])]) }
    guard case let .array(items)? = root["reactions"] else {
      throw ZodError(issues: [invalidType("array", root["reactions"], ["reactions"])])
    }
    for (i, item) in items.enumerated() {
      let base: [JSONValue] = ["reactions", .number(Double(i))]
      guard case let .object(o) = item else {
        issues.append(invalidType("object", item, base))
        continue
      }
      let name = string(o["name"], base + ["name"], regex: false, &issues)
      var users: [String] = []
      if case let .array(us)? = o["users"] {
        for (k, u) in us.enumerated() {
          if let s = string(u, base + ["users", .number(Double(k))], regex: false, &issues) { users.append(s) }
        }
      } else {
        issues.append(invalidType("array", o["users"], base + ["users"]))
      }
      if let name { out.append(Reaction(name: name, users: users)) }
    }
    if !issues.isEmpty { throw ZodError(issues: issues) }
    return out
  }
}
