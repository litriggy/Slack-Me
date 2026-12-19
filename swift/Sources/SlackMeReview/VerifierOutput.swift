import SlackMeKit

// review.ts VerifierOut + parseVerifierOutput: the verifier's answer, checked exactly as the zod schema checks it (zod
// 4.6.7 semantics as SlackMeKit's ZodLite reproduces them for config: same coercion, defaults, stripped keys, issue
// order and messages). A missing `findings` key throws: it must never read as "clean, approve".
//
//   Finding = { path: string, line: coerce.number().int().positive().nullish(), severity: enum(blocking|major|minor),
//               title_ko, body_en, why_ko: string, evidence: string.nullish(), flow_ko: string[].nullish(),
//               fix_ko: string.nullish() }
//   VerifierOut = { summary_ko, summary_en: string, findings: Finding[],
//                   dropped: { title_ko, reason_ko: string, already_raised: preprocess(v === true || v === "true") }[] = [],
//                   resolved: { title_ko, how_ko: string }[] = [] }

/// zod's ZodError for the verifier schema: `message` = JSON.stringify(issues, null, 2).
public struct VerifierSchemaError: JSErrorConvertible, CustomStringConvertible, Equatable {
  public let issues: [JSONValue]
  public var jsName: String { "ZodError" }
  public var jsMessage: String { JSONWriter.stringify(.array(issues), indent: 2) }
  public var description: String { jsMessage }
}

public struct VerifierOutput: Sendable, Equatable {
  public struct Finding: Sendable, Equatable {
    public var path: String
    /// nil when null or absent.
    public var line: Int?
    public var severity: Severity
    public var titleKo: String
    public var bodyEn: String
    public var whyKo: String
    public var evidence: String?
    public var flowKo: [String]?
    public var fixKo: String?
  }
  public struct Dropped: Sendable, Equatable {
    public var titleKo: String
    public var reasonKo: String
    public var alreadyRaised: Bool
  }
  public struct Resolved: Sendable, Equatable {
    public var titleKo: String
    public var howKo: String
  }

  public var summaryKo: String
  public var summaryEn: String
  public var findings: [Finding]
  public var dropped: [Dropped]
  public var resolved: [Resolved]
  /// zod's output object (shape order, unknown keys stripped, defaults filled): the vectors compare it.
  public var value: JSONValue

  /// `VerifierOut.parse(v)`.
  public static func parse(_ input: JSONValue) throws(VerifierSchemaError) -> VerifierOutput {
    var z = Zod()
    let out = z.object(input, path: [], shape: [
      ("summary_ko", .required, { z, v, p in z.string(v, p) }),
      ("summary_en", .required, { z, v, p in z.string(v, p) }),
      ("findings", .required, { z, v, p in z.array(v, p) { z, v, p in z.finding(v, p) } }),
      ("dropped", .defaulted, { z, v, p in z.array(v, p) { z, v, p in z.dropped(v, p) } }),
      ("resolved", .defaulted, { z, v, p in z.array(v, p) { z, v, p in z.resolved(v, p) } }),
    ])
    guard z.issues.isEmpty, let out, let o = out.objectValue else { throw VerifierSchemaError(issues: z.issues) }
    let arr = { (k: String) in o[k]?.arrayValue ?? [] }
    return VerifierOutput(
      summaryKo: o["summary_ko"]?.stringValue ?? "",
      summaryEn: o["summary_en"]?.stringValue ?? "",
      findings: arr("findings").map { f in
        Finding(
          path: f["path"]?.stringValue ?? "", line: f["line"]?.numberValue.map { Int($0) },
          severity: Severity(rawValue: f["severity"]?.stringValue ?? "") ?? .major, titleKo: f["title_ko"]?.stringValue ?? "",
          bodyEn: f["body_en"]?.stringValue ?? "", whyKo: f["why_ko"]?.stringValue ?? "", evidence: f["evidence"]?.stringValue,
          flowKo: f["flow_ko"]?.arrayValue?.compactMap(\.stringValue), fixKo: f["fix_ko"]?.stringValue)
      },
      dropped: arr("dropped").map {
        Dropped(titleKo: $0["title_ko"]?.stringValue ?? "", reasonKo: $0["reason_ko"]?.stringValue ?? "", alreadyRaised: $0["already_raised"]?.boolValue ?? false)
      },
      resolved: arr("resolved").map { Resolved(titleKo: $0["title_ko"]?.stringValue ?? "", howKo: $0["how_ko"]?.stringValue ?? "") },
      value: out)
  }
}

/// The slice of zod this schema needs. Each parser returns the output value (nil = invalid) and appends issues.
private struct Zod {
  enum Presence { case required, defaulted, nullish }
  typealias Parser = (inout Zod, JSONValue, [JSONValue]) -> JSONValue?

  var issues: [JSONValue] = []

  private static let maxSafe = 9_007_199_254_740_991.0

  mutating func invalidType(_ expected: String, _ input: JSONValue?, _ path: [JSONValue]) {
    let received = input?.zodTypeName ?? "undefined"
    issues.append(.object(JSObject([
      ("expected", .string(expected)), ("code", "invalid_type"), ("path", .array(path)),
      ("message", .string("Invalid input: expected \(expected), received \(received)")),
    ])))
  }

  /// z.object(shape) (strip): every field in shape order, unknown keys dropped.
  mutating func object(_ input: JSONValue, path: [JSONValue], shape: [(String, Presence, Parser)]) -> JSONValue? {
    guard case let .object(o) = input else {
      invalidType("object", input, path)
      return nil
    }
    var out = JSObject()
    var ok = true
    for (key, presence, parse) in shape {
      let p = path + [.string(key)]
      guard let v = o[key] else {
        switch presence {
        case .required:
          // zod runs the inner schema on undefined: a string/array reports "received undefined", the enum its
          // invalid_value issue. null is invalid for every required field here, so run it on null and fix the word.
          _ = parse(&self, .null, p)
          dropLastAsUndefined()
          ok = false
        case .defaulted: out[key] = .array([])
        case .nullish: break
        }
        continue
      }
      if presence == .nullish, v.isNull {
        out[key] = .null
        continue
      }
      if let r = parse(&self, v, p) { out[key] = r } else { ok = false }
    }
    return ok ? .object(out) : nil
  }

  /// The issue a required field produced when run on null is the one zod gives for undefined (and for the enum, the
  /// same invalid_value issue): rewrite "received null" → "received undefined".
  private mutating func dropLastAsUndefined() {
    guard case var .object(last)? = issues.last, last["code"]?.stringValue == "invalid_type", let msg = last["message"]?.stringValue else { return }
    last["message"] = .string(jsReplaceFirst(msg, "received null", "received undefined"))
    issues[issues.count - 1] = .object(last)
  }

  mutating func string(_ v: JSONValue, _ path: [JSONValue]) -> JSONValue? {
    guard case .string = v else {
      invalidType("string", v, path)
      return nil
    }
    return v
  }

  mutating func array(_ v: JSONValue, _ path: [JSONValue], _ element: Parser) -> JSONValue? {
    guard case let .array(items) = v else {
      invalidType("array", v, path)
      return nil
    }
    var out: [JSONValue] = []
    var ok = true
    for (i, item) in items.enumerated() {
      if let r = element(&self, item, path + [.number(Double(i))]) { out.append(r) } else { ok = false }
    }
    return ok ? .array(out) : nil
  }

  /// z.enum(["blocking", "major", "minor"]).
  mutating func severity(_ v: JSONValue, _ path: [JSONValue]) -> JSONValue? {
    let values: [JSONValue] = ["blocking", "major", "minor"]
    guard values.contains(where: { $0 == v }) else {
      issues.append(.object(JSObject([
        ("code", "invalid_value"), ("values", .array(values)), ("path", .array(path)),
        ("message", #"Invalid option: expected one of "blocking"|"major"|"minor""#),
      ])))
      return nil
    }
    return v
  }

  /// z.coerce.number().int().positive(): Number(input), then a finite number, a (safe) integer, > 0.
  mutating func line(_ v: JSONValue, _ path: [JSONValue]) -> JSONValue? {
    let n = jsToNumber(v)
    guard n.isFinite else {
      var fields: [(String, JSONValue)] = [("expected", "number"), ("code", "invalid_type")]
      let received = n.isNaN ? "NaN" : (n < 0 ? "-Infinity" : "Infinity")
      fields.append(("received", .string(received)))
      fields += [("path", .array(path)), ("message", .string("Invalid input: expected number, received \(received)"))]
      issues.append(.object(JSObject(fields)))
      return nil
    }
    guard n.rounded(.towardZero) == n else {
      issues.append(.object(JSObject([
        ("expected", "int"), ("format", "safeint"), ("code", "invalid_type"), ("path", .array(path)),
        ("message", "Invalid input: expected int, received number"),
      ])))
      return nil  // zod aborts the remaining checks
    }
    var ok = true
    if n > Zod.maxSafe {
      issues.append(.object(JSObject([
        ("code", "too_big"), ("maximum", .number(Zod.maxSafe)), ("note", "Integers must be within the safe integer range."),
        ("origin", "int"), ("inclusive", true), ("path", .array(path)),
        ("message", .string("Too big: expected int to be <=\(jsNumberToString(Zod.maxSafe))")),
      ])))
      ok = false
    } else if n < -Zod.maxSafe {
      issues.append(.object(JSObject([
        ("code", "too_small"), ("minimum", .number(-Zod.maxSafe)), ("note", "Integers must be within the safe integer range."),
        ("origin", "int"), ("inclusive", true), ("path", .array(path)),
        ("message", .string("Too small: expected int to be >=\(jsNumberToString(-Zod.maxSafe))")),
      ])))
      ok = false
    }
    if !(n > 0) {
      issues.append(.object(JSObject([
        ("origin", "number"), ("code", "too_small"), ("minimum", 0), ("inclusive", false), ("path", .array(path)),
        ("message", "Too small: expected number to be >0"),
      ])))
      ok = false
    }
    return ok ? .number(n == 0 ? 0 : n) : nil
  }

  mutating func finding(_ v: JSONValue, _ path: [JSONValue]) -> JSONValue? {
    object(v, path: path, shape: [
      ("path", .required, { z, v, p in z.string(v, p) }),
      ("line", .nullish, { z, v, p in z.line(v, p) }),
      ("severity", .required, { z, v, p in z.severity(v, p) }),
      ("title_ko", .required, { z, v, p in z.string(v, p) }),
      ("body_en", .required, { z, v, p in z.string(v, p) }),
      ("why_ko", .required, { z, v, p in z.string(v, p) }),
      ("evidence", .nullish, { z, v, p in z.string(v, p) }),
      ("flow_ko", .nullish, { z, v, p in z.array(v, p) { z, v, p in z.string(v, p) } }),
      ("fix_ko", .nullish, { z, v, p in z.string(v, p) }),
    ])
  }

  mutating func dropped(_ v: JSONValue, _ path: [JSONValue]) -> JSONValue? {
    guard case let .object(o) = v else {
      invalidType("object", v, path)
      return nil
    }
    let base = object(v, path: path, shape: [
      ("title_ko", .required, { z, v, p in z.string(v, p) }),
      ("reason_ko", .required, { z, v, p in z.string(v, p) }),
    ])
    // already_raised: z.preprocess((v) => v === true || v === "true", z.boolean()) — always a boolean, never an issue.
    let raw = o["already_raised"]
    let flag = raw == .bool(true) || raw == .string("true")
    guard case var .object(out)? = base else { return nil }
    out["already_raised"] = .bool(flag)
    return .object(out)
  }

  mutating func resolved(_ v: JSONValue, _ path: [JSONValue]) -> JSONValue? {
    object(v, path: path, shape: [
      ("title_ko", .required, { z, v, p in z.string(v, p) }),
      ("how_ko", .required, { z, v, p in z.string(v, p) }),
    ])
  }
}
