import Foundation

// JavaScript regular expressions on NSRegularExpression (ICU), with JS semantics where ICU differs:
//   \d \w \b \B   ASCII only, as in JS (ICU's are Unicode-aware: `\b0x…\b` after Hangul matches differently)
//   \s \S         the JS whitespace set (ICU's lacks \v and U+FEFF)
//   .             anything but \n \r U+2028 U+2029 (ICU also stops at \v \f U+0085); with `s`, anything
//   ^ $           input start/end only; with `m`, also after/before \n \r U+2028 U+2029 (ICU's `$` matches before a
//                 final line break and knows more line terminators)
//   [^] []        any / nothing;  \p{…} only with the `u` flag (without it `\p` is a plain "p", as in JS)
//   classes       every literal is escaped for ICU's set syntax ("[", "&&", "--", "[:", "{" mean something there)
// Positions are UTF-16 offsets, like JS string indexes. Replacement templates follow String.prototype.replace
// ($&, $1, $<name>, $$, $`, $'); a replacement CALLBACK's result is inserted literally.
// Not modelled (none of the bot's patterns need them): sticky `y`, `i` with non-ASCII special foldings
// (ICU folds ſ/K to s/k), unbounded lookbehind, Annex-B octal escapes.

public struct JSRegexError: Error, Sendable, CustomStringConvertible {
  public let message: String
  public var description: String { message }
}

/// One match: `m.index`, `m[0]`, `m[1]`…, `m.groups`.
public struct JSMatch: Sendable {
  /// UTF-16 offsets into the subject.
  public let range: Range<Int>
  public let value: String
  /// Capture groups 1…n; nil when the group did not participate (JS `undefined`).
  public let groups: [String?]
  public let named: [String: String?]
  public var index: Int { range.lowerBound }
  /// `m[i]`: 0 is the whole match.
  public subscript(i: Int) -> String? { i == 0 ? value : (i - 1 < groups.count ? groups[i - 1] : nil) }
}

public struct JSRegex: Sendable, CustomStringConvertible {
  public let source: String
  public let flags: String
  public var global: Bool { flags.contains("g") }
  /// Named groups, in pattern order (JS `m.groups` keys).
  public var groupNames: [String] { box.names }
  private let box: RegexBox

  private final class RegexBox: @unchecked Sendable {  // NSRegularExpression is immutable and thread-safe
    let re: NSRegularExpression
    let names: [String]
    init(_ re: NSRegularExpression, _ names: [String]) {
      self.re = re
      self.names = names
    }
  }

  /// `new RegExp(source, flags)` for a pattern built at run time. Throws for patterns ICU cannot express.
  public init(compiling source: String, _ flags: String = "") throws {
    self.source = source
    self.flags = flags
    let translated = try JSRegex.translate(source, flags: Set(flags))
    var options: NSRegularExpression.Options = []
    if flags.contains("i") { options.insert(.caseInsensitive) }
    do {
      box = RegexBox(try NSRegularExpression(pattern: translated.pattern, options: options), translated.names)
    } catch {
      throw JSRegexError(message: "invalid regex /\(source)/\(flags): \(error)")
    }
  }

  /// A pattern known to be valid (a literal in the code): traps on a typo.
  public init(_ literal: String, _ flags: String = "", file: StaticString = #fileID, line: UInt = #line) {
    do { try self.init(compiling: literal, flags) } catch { fatalError("\(error)", file: file, line: line) }
  }

  /// `/source/flags`.
  public var description: String { "/\(source)/\(flags)" }

  // MARK: matching

  /// `re.test(s)` (a non-sticky test from the start; `lastIndex` is never kept).
  public func test(_ s: String) -> Bool { firstMatch(Array(s.utf16), from: 0) != nil }

  /// The first match at or after UTF-16 offset `from` (`re.exec(s)` with lastIndex = from).
  public func exec(_ s: String, from: Int = 0) -> JSMatch? { firstMatch(Array(s.utf16), from: from) }

  /// `s.match(re)` without the `g` flag: the first match with its groups.
  public func firstMatch(in s: String) -> JSMatch? { exec(s) }

  /// `[...s.matchAll(re)]`: every match, empty matches advancing one code unit.
  public func allMatches(in s: String) -> [JSMatch] { allMatches(Array(s.utf16)) }

  /// `s.replace(re, template)`: the first match, or every match with the `g` flag. `$&`, `$1`, `$<name>`… apply.
  public func replace(_ s: String, with template: String) -> String {
    let u = Array(s.utf16)
    return replace(u) { m in
      jsExpandReplacement(template, matched: m.value, position: m.index, subject: u, groups: m.groups, named: box.names.isEmpty ? nil : m.named)
    }
  }

  /// `s.replace(re, (m, …) => …)`: the callback's string goes in literally.
  public func replace(_ s: String, using fn: (JSMatch) -> String) -> String { replace(Array(s.utf16), fn) }

  /// `s.split(re)`: JS's algorithm (captures are spliced into the result; an empty match at the start is skipped).
  public func split(_ s: String, limit: Int? = nil) -> [String] {
    let u = Array(s.utf16)
    let subject = Subject(u)
    let lim = limit ?? Int.max
    var out: [String] = []
    if lim == 0 { return out }
    if u.isEmpty { return search(subject, from: 0, anchored: true) == nil ? [s] : [] }
    var p = 0
    var q = 0
    while q < u.count {
      guard let m = search(subject, from: q, anchored: true), m.range.upperBound != p else {
        q += 1
        continue
      }
      let e = m.range.upperBound
      out.append(jsString(utf16: u[p..<q]))
      if out.count == lim { return out }
      for g in m.groups {
        out.append(g ?? "")  // JS pushes undefined; as a string that is not representable: ""
        if out.count == lim { return out }
      }
      p = e
      q = p
    }
    out.append(jsString(utf16: u[p...]))
    return out
  }

  // MARK: internals

  /// The subject as NSString once per operation, plus its code units for slicing.
  private struct Subject {
    let u: [UInt16]
    let ns: NSString
    init(_ u: [UInt16]) {
      self.u = u
      ns = NSString(characters: u, length: u.count)
    }
    func slice(_ r: NSRange) -> String? {
      r.location == NSNotFound ? nil : jsString(utf16: u[r.location..<(r.location + r.length)])
    }
  }

  private func makeMatch(_ r: NSTextCheckingResult, _ s: Subject) -> JSMatch {
    var groups: [String?] = []
    if r.numberOfRanges > 1 { for i in 1..<r.numberOfRanges { groups.append(s.slice(r.range(at: i))) } }
    var named: [String: String?] = [:]
    for n in box.names { named[n] = s.slice(r.range(withName: n)) }
    let whole = r.range
    return JSMatch(
      range: whole.location..<(whole.location + whole.length), value: s.slice(whole) ?? "", groups: groups, named: named)
  }

  private func search(_ s: Subject, from: Int, anchored: Bool = false) -> JSMatch? {
    guard from <= s.u.count else { return nil }
    var opts: NSRegularExpression.MatchingOptions = [.withTransparentBounds, .withoutAnchoringBounds]
    if anchored { opts.insert(.anchored) }
    let range = NSRange(location: from, length: s.u.count - from)
    guard let r = box.re.firstMatch(in: s.ns as String, options: opts, range: range) else { return nil }
    return makeMatch(r, s)
  }

  private func firstMatch(_ u: [UInt16], from: Int) -> JSMatch? { search(Subject(u), from: from) }

  private func allMatches(_ u: [UInt16]) -> [JSMatch] {
    let s = Subject(u)
    var out: [JSMatch] = []
    var last = 0
    while last <= u.count, let m = search(s, from: last) {
      out.append(m)
      last = m.range.isEmpty ? m.range.upperBound + 1 : m.range.upperBound
    }
    return out
  }

  private func replace(_ u: [UInt16], _ fn: (JSMatch) -> String) -> String {
    let matches = global ? allMatches(u) : (firstMatch(u, from: 0).map { [$0] } ?? [])
    guard !matches.isEmpty else { return jsString(utf16: u) }
    var out: [UInt16] = []
    var last = 0
    for m in matches {
      out += u[last..<m.range.lowerBound]
      out += Array(fn(m).utf16)
      last = m.range.upperBound
    }
    out += u[last...]
    return jsString(utf16: out)
  }

  // MARK: translation

  private static let wordSet = "A-Za-z0-9_"
  private static let wsSet =
    "\\x{09}\\x{0A}\\x{0B}\\x{0C}\\x{0D}\\x{20}\\x{A0}\\x{1680}\\x{2000}-\\x{200A}\\x{2028}\\x{2029}\\x{202F}\\x{205F}\\x{3000}\\x{FEFF}"
  private static let lineTerminators = "\\x{0A}\\x{0D}\\x{2028}\\x{2029}"
  private static let anyChar = "[\\x{0}-\\x{10FFFF}]"
  private static let wordBoundary = "(?:(?<=[A-Za-z0-9_])(?![A-Za-z0-9_])|(?<![A-Za-z0-9_])(?=[A-Za-z0-9_]))"
  private static let nonWordBoundary = "(?:(?<=[A-Za-z0-9_])(?=[A-Za-z0-9_])|(?<![A-Za-z0-9_])(?![A-Za-z0-9_]))"

  struct Translated {
    let pattern: String
    let names: [String]
  }

  private static func hex(_ v: UInt32) -> String { "\\x{" + String(v, radix: 16, uppercase: true) + "}" }

  private static func isHex(_ c: Unicode.Scalar) -> Bool {
    switch c.value {
    case 0x30...0x39, 0x41...0x46, 0x61...0x66: return true
    default: return false
    }
  }

  private static func isDigit(_ c: Unicode.Scalar) -> Bool { c.value >= 0x30 && c.value <= 0x39 }

  /// An ICU-safe literal outside a class.
  private static func literal(_ v: UInt32) -> String {
    switch v {
    case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return String(UnicodeScalar(v)!)
    default: return hex(v)
    }
  }

  static func translate(_ source: String, flags: Set<Character>) throws -> Translated {
    // `new RegExp("")` is /(?:)/: it matches the empty string everywhere (ICU refuses an empty pattern).
    let u = Array((source.isEmpty ? "(?:)" : source).unicodeScalars)
    let unicode = flags.contains("u")
    let multiline = flags.contains("m")
    let dotAll = flags.contains("s")
    var out = ""
    var names: [String] = []
    var i = 0

    func fail(_ why: String) -> JSRegexError { JSRegexError(message: "/\(source)/: \(why)") }

    /// \uXXXX, \u{…} (u flag) or \xHH after the backslash and letter; nil when not a valid escape (identity escape).
    func numericEscape(_ letter: Unicode.Scalar, at j: Int) -> (UInt32, Int)? {
      if letter == "x" {
        guard j + 1 < u.count, isHex(u[j]), isHex(u[j + 1]) else { return nil }
        return (UInt32(String(String.UnicodeScalarView(u[j...(j + 1)])), radix: 16)!, j + 2)
      }
      if letter == "u" {
        if unicode, j < u.count, u[j] == "{" {
          var k = j + 1
          while k < u.count, isHex(u[k]) { k += 1 }
          guard k < u.count, u[k] == "}", k > j + 1 else { return nil }
          return (UInt32(String(String.UnicodeScalarView(u[(j + 1)..<k])), radix: 16)!, k + 1)
        }
        guard j + 3 < u.count, (j...(j + 3)).allSatisfy({ isHex(u[$0]) }) else { return nil }
        return (UInt32(String(String.UnicodeScalarView(u[j...(j + 3)])), radix: 16)!, j + 4)
      }
      return nil
    }

    enum ClassAtom {
      case char(UInt32)
      case set(String)
    }

    /// One class atom at `j` (inside [...]); returns it and the next index.
    func classAtom(_ j: Int) throws -> (ClassAtom, Int) {
      let c = u[j]
      guard c == "\\" else { return (.char(c.value), j + 1) }
      guard j + 1 < u.count else { throw fail("\\ at end of pattern") }
      let e = u[j + 1]
      switch e {
      case "d": return (.set("0-9"), j + 2)
      case "D": return (.set("[^0-9]"), j + 2)
      case "w": return (.set(wordSet), j + 2)
      case "W": return (.set("[^\(wordSet)]"), j + 2)
      case "s": return (.set(wsSet), j + 2)
      case "S": return (.set("[^\(wsSet)]"), j + 2)
      case "b": return (.char(0x08), j + 2)
      case "t": return (.char(0x09), j + 2)
      case "n": return (.char(0x0A), j + 2)
      case "v": return (.char(0x0B), j + 2)
      case "f": return (.char(0x0C), j + 2)
      case "r": return (.char(0x0D), j + 2)
      case "0" where !(j + 2 < u.count && isDigit(u[j + 2])): return (.char(0), j + 2)
      case "c":
        if j + 2 < u.count, u[j + 2].properties.isAlphabetic, u[j + 2].isASCII { return (.char(u[j + 2].value % 32), j + 3) }
        return (.char(0x5C), j + 1)
      case "p", "P":
        guard unicode else { return (.char(e.value), j + 2) }
        guard let close = u[(j + 2)...].firstIndex(of: "}"), j + 2 < u.count, u[j + 2] == "{" else { throw fail("bad \\p") }
        return (.set(String(String.UnicodeScalarView(u[j...close]))), close + 1)
      case "x", "u":
        if let (v, next) = numericEscape(e, at: j + 2) { return (.char(v), next) }
        return (.char(e.value), j + 2)
      default:
        return (.char(e.value), j + 2)
      }
    }

    func emitClassChar(_ v: UInt32) -> String { literal(v) }

    while i < u.count {
      let c = u[i]
      switch c {
      case "\\":
        guard i + 1 < u.count else { throw fail("\\ at end of pattern") }
        let e = u[i + 1]
        i += 2
        switch e {
        case "d": out += "[0-9]"
        case "D": out += "[^0-9]"
        case "w": out += "[\(wordSet)]"
        case "W": out += "[^\(wordSet)]"
        case "s": out += "[\(wsSet)]"
        case "S": out += "[^\(wsSet)]"
        case "b": out += wordBoundary
        case "B": out += nonWordBoundary
        case "t": out += hex(0x09)
        case "n": out += hex(0x0A)
        case "v": out += hex(0x0B)
        case "f": out += hex(0x0C)
        case "r": out += hex(0x0D)
        case "0" where !(i < u.count && isDigit(u[i])): out += hex(0)
        case "1"..."9":
          var digits = String(e)
          while i < u.count, isDigit(u[i]) {
            digits.unicodeScalars.append(u[i])
            i += 1
          }
          out += "\\" + digits
        case "k":
          guard i < u.count, u[i] == "<", let close = u[i...].firstIndex(of: ">") else {
            out += literal(e.value)
            break
          }
          out += "\\k" + String(String.UnicodeScalarView(u[i...close]))
          i = close + 1
        case "p", "P":
          guard unicode else {
            out += literal(e.value)
            break
          }
          guard i < u.count, u[i] == "{", let close = u[i...].firstIndex(of: "}") else { throw fail("bad \\p") }
          out += "\\" + String(e) + String(String.UnicodeScalarView(u[i...close]))
          i = close + 1
        case "c":
          if i < u.count, u[i].isASCII, u[i].properties.isAlphabetic {
            out += hex(u[i].value % 32)
            i += 1
          } else {
            out += hex(0x5C) + "c"
          }
        case "x", "u":
          if let (v, next) = numericEscape(e, at: i) {
            out += hex(v)
            i = next
          } else {
            out += literal(e.value)
          }
        default:
          // Identity escape: the character itself.
          out += literal(e.value)
        }
      case "[":
        var j = i + 1
        var negate = false
        if j < u.count, u[j] == "^" {
          negate = true
          j += 1
        }
        var items: [String] = []
        var closed = false
        while j < u.count {
          if u[j] == "]" {
            closed = true
            j += 1
            break
          }
          let (a, next) = try classAtom(j)
          j = next
          // A range "x-y" needs single characters on both sides; otherwise "-" is literal (Annex B).
          if j + 1 < u.count, u[j] == "-", u[j + 1] != "]" {
            let (b, after) = try classAtom(j + 1)
            if case let .char(x) = a, case let .char(y) = b {
              guard x <= y else { throw fail("range out of order in character class") }
              items.append(emitClassChar(x) + "-" + emitClassChar(y))
              j = after
              continue
            }
            switch a {
            case let .char(x): items.append(emitClassChar(x))
            case let .set(s): items.append(s)
            }
            items.append(emitClassChar(0x2D))
            switch b {
            case let .char(y): items.append(emitClassChar(y))
            case let .set(s): items.append(s)
            }
            j = after
            continue
          }
          switch a {
          case let .char(x): items.append(emitClassChar(x))
          case let .set(s): items.append(s)
          }
        }
        guard closed else { throw fail("unterminated character class") }
        if items.isEmpty {
          out += negate ? anyChar : "(?!)"
        } else {
          out += "[" + (negate ? "^" : "") + items.joined() + "]"
        }
        i = j
      case ".":
        out += dotAll ? anyChar : "[^\(lineTerminators)]"
        i += 1
      case "^":
        out += multiline ? "(?<![^\(lineTerminators)])" : "^"
        i += 1
      case "$":
        out += multiline ? "(?![^\(lineTerminators)])" : "(?!\(anyChar))"
        i += 1
      case "{":
        // A quantifier {n}, {n,}, {n,m}; otherwise a literal brace (Annex B).
        var j = i + 1
        var sawDigit = false
        while j < u.count, isDigit(u[j]) {
          j += 1
          sawDigit = true
        }
        if sawDigit, j < u.count, u[j] == "," {
          j += 1
          while j < u.count, isDigit(u[j]) { j += 1 }
        }
        if sawDigit, j < u.count, u[j] == "}" {
          out += String(String.UnicodeScalarView(u[i...j]))
          i = j + 1
        } else {
          out += hex(0x7B)
          i += 1
        }
      case "}":
        out += hex(0x7D)
        i += 1
      case "]":
        out += hex(0x5D)
        i += 1
      case "(":
        // Named group: remember the name for `groups` / `$<name>`.
        if i + 2 < u.count, u[i + 1] == "?", u[i + 2] == "<", i + 3 < u.count, u[i + 3] != "=", u[i + 3] != "!",
          let close = u[(i + 3)...].firstIndex(of: ">")
        {
          names.append(String(String.UnicodeScalarView(u[(i + 3)..<close])))
        }
        out.unicodeScalars.append(c)
        i += 1
      case "#", " ", "\t", "\n", "\r":
        out += hex(c.value)  // literal (ICU's comment mode is off, but be explicit)
        i += 1
      default:
        if c.isASCII {
          out.unicodeScalars.append(c)
        } else {
          out += hex(c.value)
        }
        i += 1
      }
    }
    return Translated(pattern: out, names: names)
  }
}
