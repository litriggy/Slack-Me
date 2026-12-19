// The slice of zod v4 (4.6.7) that config.ts uses, reproduced exactly: the parse OUTPUT (defaults filled, shape order,
// unknown keys stripped from z.object and kept by z.looseObject, optional keys left out) and the ISSUES (same codes,
// fields, key order, messages and order: schema order, array index order, all issues collected). ZodError.message is
// JSON.stringify(issues, null, 2).

/// One zod issue, as an ordered JS object (code-specific keys in zod's order, then "path", then "message").
public struct ConfigIssue: Sendable, Equatable {
  public var object: JSObject
  public init(_ object: JSObject) { self.object = object }
  init(_ pairs: [(String, JSONValue)]) { object = JSObject(pairs) }
  public var code: String { object["code"]?.stringValue ?? "" }
  public var message: String { object["message"]?.stringValue ?? "" }
  public var path: [JSONValue] { object["path"]?.arrayValue ?? [] }
  /// `i.path.join(".")` (app-save's error lines).
  public var pathString: String { path.map { jsToString($0) }.joined(separator: ".") }
}

indirect enum ZSchema: Sendable {
  case string(regex: JSRegex?)
  /// int: z.number().int(); checks run in declaration order.
  case number(int: Bool, checks: [ZNumberCheck])
  case boolean
  /// z.enum([...]) / z.literal(v): one of these primitive values (strict equality).
  case oneOf([JSONValue])
  case array(ZSchema)
  case object([(String, ZField)], mode: ZObjectMode)
  /// z.record(z.string(), value), or z.record(z.string().regex(key), value): a string-keyed map (Swift-only blocks).
  case record(ZSchema, key: JSRegex? = nil)
}

/// z.object (unknown keys dropped), z.looseObject (kept), z.strictObject (refused: "unrecognized_keys").
enum ZObjectMode: Sendable { case strip, loose, strict }

enum ZNumberCheck: Sendable {
  case positive
  case min(Double)
  case max(Double)
}

enum ZPresence: Sendable {
  case required
  /// `.default(v)`: undefined → v as is.
  case defaulted(JSONValue)
  /// `.prefault(v)`: undefined → v parsed through the schema.
  case prefaulted(JSONValue)
  /// `.optional()`: undefined → key left out.
  case optional
}

struct ZField: Sendable {
  let schema: ZSchema
  let presence: ZPresence
}

private func num(_ d: Double) -> JSONValue { .number(d) }
private func pathValue(_ p: [JSONValue]) -> JSONValue { .array(p) }

/// zod's parse: the output value (nil = absent) and the issues.
func zParse(_ input: JSONValue?, _ field: ZField, path: [JSONValue], issues: inout [ConfigIssue]) -> JSONValue? {
  guard let input else {
    switch field.presence {
    case .required:
      issues.append(invalidType(expected: zExpected(field.schema), received: "undefined", path: path))
      return nil
    case let .defaulted(v): return v
    case let .prefaulted(v): return zParseValue(v, field.schema, path: path, issues: &issues)
    case .optional: return nil
    }
  }
  return zParseValue(input, field.schema, path: path, issues: &issues)
}

private func zExpected(_ s: ZSchema) -> String {
  switch s {
  case .string: return "string"
  case .number: return "number"
  case .boolean: return "boolean"
  case .oneOf: return "enum"
  case .array: return "array"
  case .object: return "object"
  case .record: return "record"
  }
}

private func invalidType(expected: String, received: String, path: [JSONValue]) -> ConfigIssue {
  ConfigIssue([
    ("expected", .string(expected)), ("code", "invalid_type"), ("path", pathValue(path)),
    ("message", .string("Invalid input: expected \(expected), received \(received)")),
  ])
}

func zParseValue(_ input: JSONValue, _ schema: ZSchema, path: [JSONValue], issues: inout [ConfigIssue]) -> JSONValue? {
  switch schema {
  case let .string(regex):
    guard case let .string(s) = input else {
      issues.append(invalidType(expected: "string", received: input.zodTypeName, path: path))
      return nil
    }
    if let regex, !regex.test(s) {
      let pattern = "/\(regex.source)/\(regex.flags)"
      issues.append(ConfigIssue([
        ("origin", "string"), ("code", "invalid_format"), ("format", "regex"), ("pattern", .string(pattern)),
        ("path", pathValue(path)), ("message", .string("Invalid string: must match pattern \(pattern)")),
      ]))
    }
    return input

  case let .number(int, checks):
    guard case let .number(n) = input else {
      issues.append(invalidType(expected: "number", received: input.zodTypeName, path: path))
      return nil
    }
    // JSON can still produce ±Infinity (1e400): zod refuses it with an extra "received" field.
    guard n.isFinite else {
      let received = n < 0 ? "-Infinity" : "Infinity"
      issues.append(ConfigIssue([
        ("expected", "number"), ("code", "invalid_type"), ("received", .string(received)), ("path", pathValue(path)),
        ("message", .string("Invalid input: expected number, received \(received)")),
      ]))
      return nil
    }
    let maxSafe = 9_007_199_254_740_991.0
    if int {
      guard n.rounded(.towardZero) == n else {
        issues.append(ConfigIssue([
          ("expected", "int"), ("format", "safeint"), ("code", "invalid_type"), ("path", pathValue(path)),
          ("message", "Invalid input: expected int, received number"),
        ]))
        return nil  // zod aborts the remaining checks
      }
      if n > maxSafe {
        issues.append(ConfigIssue([
          ("code", "too_big"), ("maximum", num(maxSafe)), ("note", "Integers must be within the safe integer range."),
          ("origin", "int"), ("inclusive", true), ("path", pathValue(path)),
          ("message", .string("Too big: expected int to be <=\(jsNumberToString(maxSafe))")),
        ]))
      } else if n < -maxSafe {
        issues.append(ConfigIssue([
          ("code", "too_small"), ("minimum", num(-maxSafe)), ("note", "Integers must be within the safe integer range."),
          ("origin", "int"), ("inclusive", true), ("path", pathValue(path)),
          ("message", .string("Too small: expected int to be >=\(jsNumberToString(-maxSafe))")),
        ]))
      }
    }
    for c in checks {
      switch c {
      case .positive where !(n > 0):
        issues.append(tooSmall(0, inclusive: false, path))
      case let .min(m) where !(n >= m):
        issues.append(tooSmall(m, inclusive: true, path))
      case let .max(m) where !(n <= m):
        issues.append(ConfigIssue([
          ("origin", "number"), ("code", "too_big"), ("maximum", num(m)), ("inclusive", true), ("path", pathValue(path)),
          ("message", .string("Too big: expected number to be <=\(jsNumberToString(m))")),
        ]))
      default: break
      }
    }
    return .number(n == 0 ? 0 : n)  // -0 prints as 0 anyway

  case .boolean:
    guard case .bool = input else {
      issues.append(invalidType(expected: "boolean", received: input.zodTypeName, path: path))
      return nil
    }
    return input

  case let .oneOf(values):
    guard values.contains(where: { $0 == input }) else {
      // zod: one value → "Invalid input: expected <v>", several → "Invalid option: expected one of <a>|<b>", strings
      // printed as "${v}" (stringifyPrimitive), anything else as String(v).
      func prim(_ v: JSONValue) -> String { v.stringValue.map { "\"\($0)\"" } ?? jsToString(v) }
      let message = values.count == 1
        ? "Invalid input: expected \(prim(values[0]))"
        : "Invalid option: expected one of " + values.map(prim).joined(separator: "|")
      issues.append(ConfigIssue([("code", "invalid_value"), ("values", .array(values)), ("path", pathValue(path)), ("message", .string(message))]))
      return nil
    }
    return input

  case let .array(element):
    guard case let .array(items) = input else {
      issues.append(invalidType(expected: "array", received: input.zodTypeName, path: path))
      return nil
    }
    var out: [JSONValue] = []
    for (i, item) in items.enumerated() {
      if let v = zParseValue(item, element, path: path + [.number(Double(i))], issues: &issues) { out.append(v) }
    }
    return .array(out)

  case let .record(valueSchema, keyRegex):
    guard case let .object(o) = input else {
      issues.append(invalidType(expected: "record", received: input.zodTypeName, path: path))
      return nil
    }
    var out = JSObject()
    for (k, v) in o where k != "__proto__" {
      // zod v4: a key its key schema refuses is one "invalid_key" issue carrying the key's own issues (path []).
      if let keyRegex, !keyRegex.test(k) {
        var inner: [ConfigIssue] = []
        _ = zParseValue(.string(k), .string(regex: keyRegex), path: [], issues: &inner)
        issues.append(ConfigIssue([
          ("code", "invalid_key"), ("origin", "record"), ("issues", .array(inner.map { .object($0.object) })),
          ("path", pathValue(path + [.string(k)])), ("message", "Invalid key in record"),
        ]))
        continue
      }
      if let pv = zParseValue(v, valueSchema, path: path + [.string(k)], issues: &issues) { out[k] = pv }
    }
    return .object(out)

  case let .object(shape, mode):
    guard case let .object(o) = input else {
      issues.append(invalidType(expected: "object", received: input.zodTypeName, path: path))
      return nil
    }
    var out = JSObject()
    for (key, field) in shape {
      if let v = zParse(o[key], field, path: path + [.string(key)], issues: &issues) { out[key] = v }
    }
    let unknown = o.keys.filter { k in !shape.contains(where: { jsStrictEquals($0.0, k) }) }
    switch mode {
    case .strip: break
    case .loose:
      // Unknown keys stay, in input order ("__proto__" sets the prototype in JS instead: it never shows).
      for k in unknown where k != "__proto__" { out[k] = o[k] }
    case .strict:
      if !unknown.isEmpty {
        let listed = unknown.map { JSONWriter.quote($0) }.joined(separator: ", ")
        issues.append(ConfigIssue([
          ("code", "unrecognized_keys"), ("keys", .array(unknown.map { .string($0) })), ("path", pathValue(path)),
          ("message", .string("Unrecognized key\(unknown.count == 1 ? "" : "s"): \(listed)")),
        ]))
      }
    }
    return .object(out)
  }
}

private func tooSmall(_ m: Double, inclusive: Bool, _ path: [JSONValue]) -> ConfigIssue {
  ConfigIssue([
    ("origin", "number"), ("code", "too_small"), ("minimum", num(m)), ("inclusive", .bool(inclusive)),
    ("path", pathValue(path)), ("message", .string("Too small: expected number to be \(inclusive ? ">=" : ">")\(jsNumberToString(m))")),
  ])
}
