// JSON.stringify, byte for byte: JS key order, no "/" escaping, lowercase \u00XX for control characters, numbers as
// Number::toString (non-finite → null), `JSON.stringify(v, null, indent)` layout with "{}"/"[]" for empty
// containers. Values JS would omit (undefined) have no JSONValue: leave the key out of the object.

public enum JSONWriter {
  /// `JSON.stringify(value)` (indent 0) or `JSON.stringify(value, null, indent)`.
  public static func stringify(_ value: JSONValue, indent: Int = 0) -> String {
    var out: [UInt8] = []
    out.reserveCapacity(256)
    write(value, into: &out, indent: min(max(indent, 0), 10), level: 0)
    return String(decoding: out, as: UTF8.self)
  }

  /// The UTF-8 bytes of `JSON.stringify(...)`.
  public static func data(_ value: JSONValue, indent: Int = 0) -> [UInt8] {
    var out: [UInt8] = []
    write(value, into: &out, indent: min(max(indent, 0), 10), level: 0)
    return out
  }

  /// `JSON.stringify(s)` for one string.
  public static func quote(_ s: String) -> String {
    var out: [UInt8] = []
    writeString(s, into: &out)
    return String(decoding: out, as: UTF8.self)
  }

  private static func newline(_ out: inout [UInt8], _ indent: Int, _ level: Int) {
    out.append(0x0A)
    out.append(contentsOf: repeatElement(0x20, count: indent * level))
  }

  private static func write(_ v: JSONValue, into out: inout [UInt8], indent: Int, level: Int) {
    switch v {
    case .null: out += Array("null".utf8)
    case let .bool(b): out += Array((b ? "true" : "false").utf8)
    case let .number(n): out += Array((n.isFinite ? jsNumberToString(n) : "null").utf8)
    case let .string(s): writeString(s, into: &out)
    case let .array(a):
      if a.isEmpty {
        out += [0x5B, 0x5D]
        return
      }
      out.append(0x5B)
      for (i, e) in a.enumerated() {
        if i > 0 { out.append(0x2C) }
        if indent > 0 { newline(&out, indent, level + 1) }
        write(e, into: &out, indent: indent, level: level + 1)
      }
      if indent > 0 { newline(&out, indent, level) }
      out.append(0x5D)
    case let .object(o):
      if o.isEmpty {
        out += [0x7B, 0x7D]
        return
      }
      out.append(0x7B)
      var first = true
      for (k, e) in o {
        if !first { out.append(0x2C) }
        first = false
        if indent > 0 { newline(&out, indent, level + 1) }
        writeString(k, into: &out)
        out.append(0x3A)
        if indent > 0 { out.append(0x20) }
        write(e, into: &out, indent: indent, level: level + 1)
      }
      if indent > 0 { newline(&out, indent, level) }
      out.append(0x7D)
    }
  }

  private static let hex: [UInt8] = Array("0123456789abcdef".utf8)

  private static func writeString(_ s: String, into out: inout [UInt8]) {
    out.append(0x22)
    for b in s.utf8 {
      switch b {
      case 0x22: out += [0x5C, 0x22]
      case 0x5C: out += [0x5C, 0x5C]
      case 0x08: out += [0x5C, 0x62]
      case 0x0C: out += [0x5C, 0x66]
      case 0x0A: out += [0x5C, 0x6E]
      case 0x0D: out += [0x5C, 0x72]
      case 0x09: out += [0x5C, 0x74]
      case 0x00..<0x20: out += [0x5C, 0x75, 0x30, 0x30, hex[Int(b >> 4)], hex[Int(b & 0xF)]]
      default: out.append(b)  // UTF-8 continuation bytes and everything else raw (Swift strings hold no lone surrogates)
      }
    }
    out.append(0x22)
  }
}
