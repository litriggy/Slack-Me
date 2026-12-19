import Foundation

// JS string semantics over UTF-16 code units. Swift's `String.count`, `prefix`, `hasPrefix`, `split(separator:)`,
// `==` and `<` work on Characters (grapheme clusters, canonical equivalence): "\r\n" is ONE Character, "e\u{301}"
// equals "é". Wherever TS parity matters, use these helpers instead.
//
// Lone surrogates: a JS string can hold half of a surrogate pair (e.g. `s.slice(0, 80)` cutting an emoji); a Swift
// String cannot. Every helper here that could produce one yields U+FFFD instead — what Node writes for it in UTF-8
// output (files, stdin, logs). Only JSON.stringify differs (Node writes the escape "\udXXX"), an accepted deviation.

/// `s.length`: UTF-16 code units.
@inlinable public func jsLength(_ s: String) -> Int { s.utf16.count }

/// A string from UTF-16 code units (lone surrogates become U+FFFD).
@inlinable public func jsString<C: Collection>(utf16 units: C) -> String where C.Element == UInt16 {
  String(decoding: units, as: UTF16.self)
}

private func clampIndex(_ i: Int, _ len: Int) -> Int { i < 0 ? max(0, len + i) : min(i, len) }

/// `s.slice(start, end)`: negative indexes count from the end.
public func jsSlice(_ s: String, _ start: Int, _ end: Int? = nil) -> String {
  let u = Array(s.utf16)
  let from = clampIndex(start, u.count)
  let to = end.map { clampIndex($0, u.count) } ?? u.count
  return from < to ? jsString(utf16: u[from..<to]) : ""
}

/// `s.substring(start, end)`: negatives are 0, the two ends are swapped when reversed.
public func jsSubstring(_ s: String, _ start: Int, _ end: Int? = nil) -> String {
  let u = Array(s.utf16)
  var a = min(max(start, 0), u.count)
  var b = min(max(end ?? u.count, 0), u.count)
  if a > b { swap(&a, &b) }
  return jsString(utf16: u[a..<b])
}

/// `s.charCodeAt(i)`; nil for NaN (out of range).
public func jsCharCodeAt(_ s: String, _ i: Int) -> UInt16? {
  let u = Array(s.utf16)
  return i >= 0 && i < u.count ? u[i] : nil
}

/// `s.charAt(i)` ("" out of range).
public func jsCharAt(_ s: String, _ i: Int) -> String { jsCharCodeAt(s, i).map { jsString(utf16: [$0]) } ?? "" }

/// `s.indexOf(search, from)` in UTF-16 units; -1 when absent.
public func jsIndexOf(_ s: String, _ search: String, _ from: Int = 0) -> Int {
  let u = Array(s.utf16)
  let p = Array(search.utf16)
  let start = min(max(from, 0), u.count)
  if p.isEmpty { return start }
  if p.count > u.count { return -1 }
  var i = start
  while i + p.count <= u.count {
    if u[i] == p[0] && u[i..<(i + p.count)].elementsEqual(p) { return i }
    i += 1
  }
  return -1
}

/// `s.lastIndexOf(search)` in UTF-16 units; -1 when absent.
public func jsLastIndexOf(_ s: String, _ search: String) -> Int {
  let u = Array(s.utf16)
  let p = Array(search.utf16)
  if p.count > u.count { return -1 }
  var i = u.count - p.count
  while i >= 0 {
    if u[i..<(i + p.count)].elementsEqual(p) { return i }
    i -= 1
  }
  return -1
}

/// `s.includes(search)` by code units.
public func jsIncludes(_ s: String, _ search: String) -> Bool { jsIndexOf(s, search) >= 0 }
/// `s.startsWith(prefix)` by code units (Swift's hasPrefix compares Characters: "e\u{301}".hasPrefix("e") is false).
public func jsStartsWith(_ s: String, _ prefix: String) -> Bool { s.utf16.starts(with: prefix.utf16) }
/// `s.endsWith(suffix)` by code units.
public func jsEndsWith(_ s: String, _ suffix: String) -> Bool { s.utf16.reversed().starts(with: suffix.utf16.reversed()) }

/// JS `WhiteSpace` + `LineTerminator` (what `trim()` removes and what `\s` matches).
public func jsIsWhitespace(_ c: UInt16) -> Bool {
  switch c {
  case 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000,
    0xFEFF:
    return true
  default: return false
  }
}

/// `s.trim()`.
public func jsTrim(_ s: String) -> String {
  let u = Array(s.utf16)
  var a = 0
  var b = u.count
  while a < b && jsIsWhitespace(u[a]) { a += 1 }
  while b > a && jsIsWhitespace(u[b - 1]) { b -= 1 }
  return a == 0 && b == u.count ? s : jsString(utf16: u[a..<b])
}

/// `s.trimStart()`.
public func jsTrimStart(_ s: String) -> String {
  let u = Array(s.utf16)
  var a = 0
  while a < u.count && jsIsWhitespace(u[a]) { a += 1 }
  return jsString(utf16: u[a...])
}

/// `s.trimEnd()`.
public func jsTrimEnd(_ s: String) -> String {
  let u = Array(s.utf16)
  var b = u.count
  while b > 0 && jsIsWhitespace(u[b - 1]) { b -= 1 }
  return jsString(utf16: u[..<b])
}

/// `s.split(sep)` with a string separator ("" splits into code units). Never merges "\r\n" (Swift's split does).
public func jsSplit(_ s: String, _ sep: String, limit: Int? = nil) -> [String] {
  let lim = limit ?? Int.max
  if lim == 0 { return [] }
  let u = Array(s.utf16)
  let p = Array(sep.utf16)
  if p.isEmpty { return Array(u.prefix(lim).map { jsString(utf16: [$0]) }) }
  var out: [String] = []
  var start = 0
  var i = 0
  while i + p.count <= u.count {
    if u[i] == p[0] && u[i..<(i + p.count)].elementsEqual(p) {
      out.append(jsString(utf16: u[start..<i]))
      if out.count >= lim { return out }
      i += p.count
      start = i
    } else {
      i += 1
    }
  }
  out.append(jsString(utf16: u[start...]))
  return Array(out.prefix(lim))
}

/// `a < b ? -1 : a > b ? 1 : 0` for JS strings: UTF-16 code unit order (Swift's `<` orders by Unicode scalars after
/// normalisation; an astral character sorts BEFORE U+E000…U+FFFF in JS).
public func jsCompare(_ a: String, _ b: String) -> Int {
  var x = a.utf16.makeIterator()
  var y = b.utf16.makeIterator()
  while true {
    switch (x.next(), y.next()) {
    case (nil, nil): return 0
    case (nil, _): return -1
    case (_, nil): return 1
    case let (p?, q?): if p != q { return p < q ? -1 : 1 }
    }
  }
}

/// `s.normalize("NFC")`.
public func jsNormalizeNFC(_ s: String) -> String { s.precomposedStringWithCanonicalMapping }

/// `s.toLowerCase()`: Unicode default lower-casing, locale-independent, with the Final_Sigma rule JS applies.
public func jsToLowerCase(_ s: String) -> String {
  var out = ""
  out.unicodeScalars.reserveCapacity(s.unicodeScalars.count)
  let scalars = Array(s.unicodeScalars)
  for (i, c) in scalars.enumerated() {
    if c.value == 0x03A3 {
      out.unicodeScalars.append(isFinalSigma(scalars, i) ? "\u{03C2}" : "\u{03C3}")
    } else {
      out.unicodeScalars.append(contentsOf: c.properties.lowercaseMapping.unicodeScalars)
    }
  }
  return out
}

/// Final_Sigma (Unicode 3.13): preceded by a cased letter (skipping case-ignorables), not followed by one.
private func isFinalSigma(_ s: [Unicode.Scalar], _ i: Int) -> Bool {
  var j = i - 1
  while j >= 0 && s[j].properties.isCaseIgnorable { j -= 1 }
  guard j >= 0, s[j].properties.isCased else { return false }
  var k = i + 1
  while k < s.count && s[k].properties.isCaseIgnorable { k += 1 }
  return !(k < s.count && s[k].properties.isCased)
}

/// `s.toUpperCase()`: Unicode default upper-casing (full mappings: "ß" → "SS").
public func jsToUpperCase(_ s: String) -> String {
  var out = ""
  for c in s.unicodeScalars { out.unicodeScalars.append(contentsOf: c.properties.uppercaseMapping.unicodeScalars) }
  return out
}

/// `s.padStart(n, pad)`.
public func jsPadStart(_ s: String, _ length: Int, _ pad: String = " ") -> String {
  let n = jsLength(s)
  guard length > n, !pad.isEmpty else { return s }
  let p = Array(pad.utf16)
  var fill: [UInt16] = []
  while fill.count < length - n { fill.append(p[fill.count % p.count]) }
  return jsString(utf16: fill) + s
}

/// `String(value)` for a JSON value (`undefined` for nil): what template literals and `String(x)` print.
public func jsToString(_ v: JSONValue?) -> String {
  guard let v else { return "undefined" }
  switch v {
  case .null: return "null"
  case let .bool(b): return b ? "true" : "false"
  case let .number(n): return jsNumberToString(n)
  case let .string(s): return s
  case let .array(a): return a.map { e in e.isNull ? "" : jsToString(e) }.joined(separator: ",")
  case .object: return "[object Object]"
  }
}

/// JS truthiness of a JSON value (`if (v)`); nil is `undefined`.
public func jsTruthy(_ v: JSONValue?) -> Bool {
  switch v {
  case nil, .null?: return false
  case let .bool(b)?: return b
  case let .number(n)?: return n != 0 && !n.isNaN
  case let .string(s)?: return !s.isEmpty
  case .array?, .object?: return true
  }
}

/// ToNumber of a JSON value (`+v`, `v < n`, `n - v`); nil is `undefined` (NaN).
public func jsToNumber(_ v: JSONValue?) -> Double {
  switch v {
  case nil: return .nan
  case .null?: return 0
  case let .bool(b)?: return b ? 1 : 0
  case let .number(n)?: return n
  case let .string(s)?: return jsNumber(s)
  case let x?: return jsNumber(jsToString(x))
  }
}

/// `Number(s)` (ToNumber on a string): trimmed; "" → 0; decimal, "Infinity", 0x/0o/0b; anything else NaN.
public func jsNumber(_ s: String) -> Double {
  let t = jsTrim(s)
  if t.isEmpty { return 0 }
  let u = Array(t.utf8)
  if u.count > 2 && u[0] == 0x30 {
    let radix: Int? = switch u[1] {
    case 0x78, 0x58: 16
    case 0x6F, 0x4F: 8
    case 0x62, 0x42: 2
    default: nil
    }
    if let radix {
      var v = 0.0
      for c in u[2...] {
        guard let d = Int(String(UnicodeScalar(c)), radix: radix) else { return .nan }
        v = v * Double(radix) + Double(d)
      }
      return v
    }
  }
  switch t {
  case "Infinity", "+Infinity": return .infinity
  case "-Infinity": return -.infinity
  default: break
  }
  // StrDecimalLiteral: [+-] (digits [. digits] | . digits) [eE [+-] digits]
  var i = 0
  if i < u.count && (u[i] == 0x2B || u[i] == 0x2D) { i += 1 }
  var digits = 0
  while i < u.count && u[i] >= 0x30 && u[i] <= 0x39 { i += 1; digits += 1 }
  if i < u.count && u[i] == 0x2E {
    i += 1
    while i < u.count && u[i] >= 0x30 && u[i] <= 0x39 { i += 1; digits += 1 }
  }
  guard digits > 0 else { return .nan }
  if i < u.count && (u[i] == 0x65 || u[i] == 0x45) {
    i += 1
    if i < u.count && (u[i] == 0x2B || u[i] == 0x2D) { i += 1 }
    var e = 0
    while i < u.count && u[i] >= 0x30 && u[i] <= 0x39 { i += 1; e += 1 }
    guard e > 0 else { return .nan }
  }
  guard i == u.count else { return .nan }
  return Double(t) ?? .nan
}

/// `String.prototype.replace/replaceAll` replacement templates (GetSubstitution) for a match:
/// `$$`, `$&`, `` $` ``, `$'`, `$1`…`$99`, `$<name>`. `groups` are the capture groups (nil = did not participate).
public func jsExpandReplacement(
  _ template: String, matched: String, position: Int, subject: [UInt16], groups: [String?],
  named: [String: String?]? = nil
) -> String {
  let t = Array(template.utf16)
  guard t.contains(0x24) else { return template }  // no "$"
  var out: [UInt16] = []
  var i = 0
  let m = Array(matched.utf16)
  while i < t.count {
    let c = t[i]
    guard c == 0x24, i + 1 < t.count else {
      out.append(c)
      i += 1
      continue
    }
    let n = t[i + 1]
    switch n {
    case 0x24: out.append(0x24); i += 2
    case 0x26: out += m; i += 2
    case 0x60: out += subject[0..<min(position, subject.count)]; i += 2
    case 0x27:
      let tail = min(position + m.count, subject.count)
      out += subject[tail...]
      i += 2
    case 0x30...0x39:
      // Two digits when that group exists, else one; $0 and out-of-range groups stay literal.
      let d1 = Int(n - 0x30)
      if i + 2 < t.count, t[i + 2] >= 0x30, t[i + 2] <= 0x39 {
        let d2 = d1 * 10 + Int(t[i + 2] - 0x30)
        if d2 >= 1 && d2 <= groups.count {
          out += Array((groups[d2 - 1] ?? "").utf16)
          i += 3
          continue
        }
      }
      if d1 >= 1 && d1 <= groups.count {
        out += Array((groups[d1 - 1] ?? "").utf16)
        i += 2
      } else {
        out.append(c)
        i += 1
      }
    case 0x3C:
      guard let named else {
        out.append(c)
        i += 1
        break
      }
      if let close = t[(i + 2)...].firstIndex(of: 0x3E) {
        let name = jsString(utf16: t[(i + 2)..<close])
        if let v = named[name] { out += Array((v ?? "").utf16) }
        i = close + 1
      } else {
        out.append(c)
        i += 1
      }
    default:
      out.append(c)
      i += 1
    }
  }
  return jsString(utf16: out)
}

/// `s.replace(search, replacement)` with a STRING pattern: the first occurrence; `$&`, `$$`… still apply.
public func jsReplaceFirst(_ s: String, _ search: String, _ replacement: String) -> String {
  let at = jsIndexOf(s, search)
  guard at >= 0 else { return s }
  let u = Array(s.utf16)
  let n = search.utf16.count
  let rep = jsExpandReplacement(replacement, matched: search, position: at, subject: u, groups: [])
  return jsString(utf16: Array(u[..<at]) + Array(rep.utf16) + Array(u[(at + n)...]))
}

/// `s.replaceAll(search, replacement)` with a STRING pattern (`$&`, `$$`… still apply; use `jsSplit(...).joined`
/// for the literal `split(x).join(y)` idiom).
public func jsReplaceAll(_ s: String, _ search: String, _ replacement: String) -> String {
  let u = Array(s.utf16)
  let p = Array(search.utf16)
  var out: [UInt16] = []
  var i = 0
  var last = 0
  if p.isEmpty {
    for k in 0...u.count {
      out += Array(jsExpandReplacement(replacement, matched: "", position: k, subject: u, groups: []).utf16)
      if k < u.count { out.append(u[k]) }
    }
    return jsString(utf16: out)
  }
  while i + p.count <= u.count {
    if u[i..<(i + p.count)].elementsEqual(p) {
      out += u[last..<i]
      out += Array(jsExpandReplacement(replacement, matched: search, position: i, subject: u, groups: []).utf16)
      i += p.count
      last = i
    } else {
      i += 1
    }
  }
  out += u[last...]
  return jsString(utf16: out)
}

extension Array {
  /// `arr.sort(cmp)` (a copy): stable, as V8's TimSort; `cmp` returns <0, 0 or >0 like a JS comparator.
  public func jsSorted(by cmp: (Element, Element) -> Double) -> [Element] {
    if count < 2 { return self }
    var a = self
    var tmp = self
    jsMergeSort(&a, &tmp, 0, count, cmp)
    return a
  }
}

extension Array where Element == String {
  /// `arr.sort()` without a comparator: UTF-16 code unit order, stable.
  public func jsSorted() -> [String] { jsSorted { Double(jsCompare($0, $1)) } }
}

private func jsMergeSort<T>(_ a: inout [T], _ tmp: inout [T], _ lo: Int, _ hi: Int, _ cmp: (T, T) -> Double) {
  if hi - lo < 2 { return }
  let mid = (lo + hi) / 2
  jsMergeSort(&a, &tmp, lo, mid, cmp)
  jsMergeSort(&a, &tmp, mid, hi, cmp)
  var i = lo
  var j = mid
  var k = lo
  while i < mid && j < hi {
    // Take from the right only when strictly smaller: equal elements keep their order.
    if cmp(a[j], a[i]) < 0 {
      tmp[k] = a[j]
      j += 1
    } else {
      tmp[k] = a[i]
      i += 1
    }
    k += 1
  }
  while i < mid { tmp[k] = a[i]; i += 1; k += 1 }
  while j < hi { tmp[k] = a[j]; j += 1; k += 1 }
  for x in lo..<hi { a[x] = tmp[x] }
}
