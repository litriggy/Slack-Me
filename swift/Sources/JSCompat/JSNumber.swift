import Foundation

// Number::toString(10) as ECMAScript specifies it (what String(n), template literals and JSON.stringify print).
// The digits are the shortest that round-trip — Swift's Double.description computes the same digits; only the
// layout differs ("1e-07" vs "1e-7", "100.0" vs "100").

/// `String(n)` for a JS number.
public func jsNumberToString(_ x: Double) -> String {
  if x.isNaN { return "NaN" }
  if x == 0 { return "0" }  // +0 and -0
  if x.isInfinite { return x < 0 ? "-Infinity" : "Infinity" }
  if x < 0 { return "-" + jsNumberToString(-x) }
  let (s, n) = shortestDigits(x)
  let k = s.count
  if k <= n && n <= 21 { return s + String(repeating: "0", count: n - k) }
  if 0 < n && n <= 21 {
    let i = s.index(s.startIndex, offsetBy: n)
    return String(s[..<i]) + "." + String(s[i...])
  }
  if -6 < n && n <= 0 { return "0." + String(repeating: "0", count: -n) + s }
  let e = n - 1
  let exp = "e" + (e < 0 ? "-" : "+") + String(abs(e))
  if k == 1 { return s + exp }
  return String(s.first!) + "." + String(s.dropFirst()) + exp
}

/// The shortest round-trip decimal digits of a positive finite double and n with value = 0.s × 10^n.
private func shortestDigits(_ x: Double) -> (String, Int) {
  let d = x.description  // e.g. "0.1", "100.0", "1e-07", "1.2345678901234568e+29"
  var mantissa = Substring(d)
  var exp = 0
  if let e = d.firstIndex(where: { $0 == "e" || $0 == "E" }) {
    mantissa = d[..<e]
    exp = Int(d[d.index(after: e)...])!
  }
  var intPart = mantissa
  var frac: Substring = ""
  if let dot = mantissa.firstIndex(of: ".") {
    intPart = mantissa[..<dot]
    frac = mantissa[mantissa.index(after: dot)...]
  }
  var digits = Array(intPart + frac)
  var n = intPart.count + exp
  var lead = 0
  while lead < digits.count - 1 && digits[lead] == "0" { lead += 1 }
  digits.removeFirst(lead)
  n -= lead
  while digits.count > 1 && digits.last == "0" { digits.removeLast() }
  return (String(digits), n)
}

/// `x.toFixed(digits)` (0 ≤ digits ≤ 100): the decimal nearest the double's exact value, an exact tie going away from
/// zero (printf rounds exact ties to even: 0.0625 → "0.063" here, "0.062" there); -0 → "0.00…"; a negative value that
/// rounds to zero keeps its "-" ("-0.00", as JS); NaN → "NaN"; |x| ≥ 1e21 → String(x). Vectors: jscompat toFixed.
public func jsToFixed(_ x: Double, _ digits: Int) -> String {
  precondition(digits >= 0 && digits <= 100, "toFixed() digits argument must be between 0 and 100")
  if x.isNaN { return "NaN" }
  guard abs(x) < 1e21 else { return jsNumberToString(x) }
  if x == 0 { return String(format: "%.\(digits)f", 0.0) }
  // x = m·2^e; an exact tie ⟺ x·10^d·2 is an odd integer ⟺ e + d + 1 + (trailing zero bits of m) == 0.
  let m = x.significandBitPattern | (x.isNormal ? 1 << 52 : 0)
  let e = (x.isNormal ? Int(x.exponent) : -1022) - 52
  let v = e + digits + 1 + m.trailingZeroBitCount == 0 ? (x > 0 ? x.nextUp : x.nextDown) : x
  return String(format: "%.\(digits)f", v)
}

