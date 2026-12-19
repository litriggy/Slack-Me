// JSON.parse, strict, with V8's exact error messages (Node 24): the same grammar, the same position (UTF-16 code
// units), "(line L column C)" and the 10-character context of "Unexpected token" messages. Iterative like V8, so
// deep nesting cannot overflow the stack. Duplicate keys: the last value wins at the first key's position.

public struct JSONParseError: Error, Sendable, CustomStringConvertible, Equatable {
  /// V8's message, e.g. "Unexpected end of JSON input".
  public let message: String
  /// `e.name` in JS.
  public var name: String { "SyntaxError" }
  public var description: String { message }
  public init(message: String) { self.message = message }
}

public enum JSONParser {
  /// `JSON.parse(text)`.
  public static func parse(_ text: String) throws(JSONParseError) -> JSONValue {
    // V8 names these four inputs whole (MessageTemplate kJsonParseShortString), only when they are the entire text.
    if shortNamed.contains(text) { throw JSONParseError(message: "\"\(text)\" is not valid JSON") }
    var p = Parser(Array(text.utf16))
    return try p.run()
  }

  private static let shortNamed: Set<String> = ["undefined", "NaN", "Infinity", "[object Object]"]

  /// `JSON.parse(fs.readFileSync(file, "utf8"))`: bytes decoded as UTF-8 (invalid sequences → U+FFFD, a BOM kept).
  public static func parse(utf8 bytes: some Collection<UInt8>) throws(JSONParseError) -> JSONValue {
    try parse(String(decoding: bytes, as: UTF8.self))
  }
}

private enum Tok {
  case string, number, lbrace, rbrace, lbrack, rbrack, trueLit, falseLit, nullLit, whitespace, colon, comma, illegal, eos
}

private enum Msg: String {
  case expectedPropNameOrRBrace = "Expected property name or '}'"
  case expectedCommaOrRBrack = "Expected ',' or ']' after array element"
  case expectedCommaOrRBrace = "Expected ',' or '}' after property value"
  case expectedColon = "Expected ':' after property name"
  case expectedDoubleQuotedPropName = "Expected double-quoted property name"
  case unterminatedString = "Unterminated string"
  case badControlCharacter = "Bad control character in string literal"
  case badEscapedCharacter = "Bad escaped character"
  case badUnicodeEscape = "Bad Unicode escape"
  case noNumberAfterMinus = "No number after minus sign"
  case exponentMissingNumber = "Exponent part is missing a number"
  case unterminatedFraction = "Unterminated fractional number"
  case nonWhitespaceAfterJSON = "Unexpected non-whitespace character after JSON"
}

private func token(_ c: UInt16) -> Tok {
  switch c {
  case 0x22: return .string
  case 0x2D, 0x30...0x39: return .number
  case 0x7B: return .lbrace
  case 0x7D: return .rbrace
  case 0x5B: return .lbrack
  case 0x5D: return .rbrack
  case 0x74: return .trueLit
  case 0x66: return .falseLit
  case 0x6E: return .nullLit
  case 0x20, 0x09, 0x0A, 0x0D: return .whitespace
  case 0x3A: return .colon
  case 0x2C: return .comma
  default: return .illegal
  }
}

private enum Container {
  case array([JSONValue])
  case object(JSObject, key: String)
}

private struct Parser {
  let src: [UInt16]
  var cursor = 0
  init(_ src: [UInt16]) { self.src = src }

  var atEnd: Bool { cursor >= src.count }
  func peek() -> Tok { atEnd ? .eos : token(src[cursor]) }

  mutating func skipWhitespace() {
    while cursor < src.count, token(src[cursor]) == .whitespace { cursor += 1 }
  }

  mutating func check(_ t: Tok) -> Bool {
    skipWhitespace()
    guard peek() == t else { return false }
    cursor += 1
    return true
  }

  mutating func expect(_ t: Tok, _ msg: Msg) throws(JSONParseError) {
    guard peek() == t else { throw report(peek(), msg) }
    cursor += 1
  }

  mutating func expectNext(_ t: Tok, _ msg: Msg) throws(JSONParseError) {
    skipWhitespace()
    try expect(t, msg)
  }

  // MARK: errors

  func location(_ pos: Int) -> (line: Int, column: Int) {
    var line = 1
    var lastBreak = 0
    var i = 0
    while i < pos {
      if src[i] == 0x0D && i + 1 < pos && src[i + 1] == 0x0A { i += 1 }
      if src[i] == 0x0D || src[i] == 0x0A {
        line += 1
        lastBreak = i + 1
      }
      i += 1
    }
    return (line, 1 + pos - lastBreak)
  }

  func at(_ pos: Int) -> String {
    let (l, c) = location(pos)
    return " in JSON at position \(pos) (line \(l) column \(c))"
  }

  func report(_ t: Tok, _ msg: Msg? = nil) -> JSONParseError {
    let pos = cursor
    if msg == .nonWhitespaceAfterJSON {
      let (l, c) = location(pos)
      return JSONParseError(message: "\(msg!.rawValue) at position \(pos) (line \(l) column \(c))")
    }
    if let msg { return JSONParseError(message: msg.rawValue + at(pos)) }
    switch t {
    case .eos: return JSONParseError(message: "Unexpected end of JSON input")
    case .number: return JSONParseError(message: "Unexpected number" + at(pos))
    case .string: return JSONParseError(message: "Unexpected string" + at(pos))
    default:
      let ch = jsString(utf16: [src[pos]])
      let n = src.count
      let k = 10
      if n >= 2 * k + 1 {
        if pos < k {
          return JSONParseError(message: "Unexpected token '\(ch)', \"\(jsString(utf16: src[0..<(pos + k)]))\"... is not valid JSON")
        } else if pos < n - k {
          let ctx = jsString(utf16: src[(pos - k)..<(pos + k)])
          return JSONParseError(message: "Unexpected token '\(ch)', ...\"\(ctx)\"... is not valid JSON")
        } else {
          return JSONParseError(message: "Unexpected token '\(ch)', ...\"\(jsString(utf16: src[(pos - k)...]))\" is not valid JSON")
        }
      }
      return JSONParseError(message: "Unexpected token '\(ch)', \"\(jsString(utf16: src))\" is not valid JSON")
    }
  }

  func unexpectedCharacter() -> JSONParseError { report(peek()) }

  // MARK: grammar

  mutating func run() throws(JSONParseError) -> JSONValue {
    var stack: [Container] = []
    var value: JSONValue
    produce: while true {
      // Produce one value (descending into containers until a scalar or an empty container).
      while true {
        skipWhitespace()
        switch peek() {
        case .string:
          cursor += 1
          value = .string(try scanString())
        case .number:
          value = .number(try scanNumber())
        case .lbrace:
          cursor += 1
          if check(.rbrace) {
            value = .object(JSObject())
            break
          }
          try expectNext(.string, .expectedPropNameOrRBrace)
          let key = try scanString()
          try expectNext(.colon, .expectedColon)
          stack.append(.object(JSObject(), key: key))
          continue
        case .lbrack:
          cursor += 1
          if check(.rbrack) {
            value = .array([])
            break
          }
          stack.append(.array([]))
          continue
        case .trueLit:
          try scanLiteral("true")
          value = .bool(true)
        case .falseLit:
          try scanLiteral("false")
          value = .bool(false)
        case .nullLit:
          try scanLiteral("null")
          value = .null
        default:
          throw unexpectedCharacter()
        }
        break
      }
      // Hand the value to its container; close containers as long as they end.
      while true {
        guard let top = stack.popLast() else {
          if !check(.eos) { throw report(peek(), .nonWhitespaceAfterJSON) }
          return value
        }
        switch top {
        case .object(var o, let key):
          o[key] = value
          if check(.comma) {
            try expectNext(.string, .expectedDoubleQuotedPropName)
            let next = try scanString()
            try expectNext(.colon, .expectedColon)
            stack.append(.object(o, key: next))
            continue produce
          }
          try expect(.rbrace, .expectedCommaOrRBrace)
          value = .object(o)
        case .array(var a):
          a.append(value)
          if check(.comma) {
            stack.append(.array(a))
            continue produce
          }
          try expect(.rbrack, .expectedCommaOrRBrack)
          value = .array(a)
        }
      }
    }
  }

  /// After the opening quote.
  mutating func scanString() throws(JSONParseError) -> String {
    var out: [UInt16] = []
    while true {
      guard cursor < src.count else { throw report(.illegal, .unterminatedString) }
      let c = src[cursor]
      if c == 0x22 {
        cursor += 1
        return jsString(utf16: out)
      }
      if c == 0x5C {
        cursor += 1
        guard cursor < src.count else { throw report(.eos) }
        let e = src[cursor]
        switch e {
        case 0x22, 0x5C, 0x2F: out.append(e)
        case 0x62: out.append(0x08)
        case 0x66: out.append(0x0C)
        case 0x6E: out.append(0x0A)
        case 0x72: out.append(0x0D)
        case 0x74: out.append(0x09)
        case 0x75:
          var v: UInt16 = 0
          for _ in 0..<4 {
            cursor += 1
            guard cursor < src.count, let d = hexValue(src[cursor]) else { throw report(.illegal, .badUnicodeEscape) }
            v = v << 4 | d
          }
          out.append(v)
        default:
          throw report(.illegal, .badEscapedCharacter)
        }
        cursor += 1
        continue
      }
      if c < 0x20 { throw report(.illegal, .badControlCharacter) }
      out.append(c)
      cursor += 1
    }
  }

  func hexValue(_ c: UInt16) -> UInt16? {
    switch c {
    case 0x30...0x39: return c - 0x30
    case 0x41...0x46: return c - 0x41 + 10
    case 0x61...0x66: return c - 0x61 + 10
    default: return nil
    }
  }

  func isDigit(_ i: Int) -> Bool { i < src.count && src[i] >= 0x30 && src[i] <= 0x39 }

  mutating func scanNumber() throws(JSONParseError) -> Double {
    let start = cursor
    if src[cursor] == 0x2D {
      cursor += 1
      guard isDigit(cursor) else { throw report(.illegal, .noNumberAfterMinus) }
    }
    if src[cursor] == 0x30 {
      cursor += 1
      if isDigit(cursor) { throw report(.number) }
    } else {
      while isDigit(cursor) { cursor += 1 }
    }
    if cursor < src.count && src[cursor] == 0x2E {
      cursor += 1
      guard isDigit(cursor) else { throw report(.illegal, .unterminatedFraction) }
      while isDigit(cursor) { cursor += 1 }
    }
    if cursor < src.count && (src[cursor] == 0x65 || src[cursor] == 0x45) {
      cursor += 1
      if cursor < src.count && (src[cursor] == 0x2B || src[cursor] == 0x2D) { cursor += 1 }
      guard isDigit(cursor) else { throw report(.illegal, .exponentMissingNumber) }
      while isDigit(cursor) { cursor += 1 }
    }
    let text = String(decoding: src[start..<cursor].map { UInt8($0) }, as: UTF8.self)
    return Double(text) ?? (text.hasPrefix("-") ? -.infinity : .infinity)
  }

  /// At the literal's first character (already known to match).
  mutating func scanLiteral(_ word: String) throws(JSONParseError) {
    let w = Array(word.utf16)
    let remaining = src.count - cursor
    if remaining >= w.count && src[cursor..<(cursor + w.count)].elementsEqual(w) {
      cursor += w.count
      return
    }
    cursor += 1
    for i in 0..<min(w.count - 1, remaining - 1) {
      if w[1 + i] != src[cursor] { throw unexpectedCharacter() }
      cursor += 1
    }
    throw report(.eos)
  }
}
