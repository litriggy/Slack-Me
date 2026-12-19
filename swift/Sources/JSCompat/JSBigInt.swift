// Decimal-string BigInt arithmetic for approvals.json `spent` (TS: BigInt(a) + BigInt(b) → .toString()). The pack
// host sends every bigint as a decimal string; this keeps them exact without a bignum library.

public struct JSBigIntError: Error, Sendable, CustomStringConvertible {
  public let message: String
  public var description: String { message }
}

/// An arbitrary-precision integer as JS BigInt parses and prints it.
public struct JSBigInt: Sendable, Equatable, Comparable, CustomStringConvertible {
  /// Base 1e9 limbs, least significant first; no leading zero limbs; empty = 0.
  private var limbs: [UInt32]
  public private(set) var negative: Bool
  private static let base: UInt64 = 1_000_000_000

  public static let zero = JSBigInt(limbs: [], negative: false)

  private init(limbs: [UInt32], negative: Bool) {
    var l = limbs
    while l.last == 0 { l.removeLast() }
    self.limbs = l
    self.negative = l.isEmpty ? false : negative
  }

  public init(_ v: Int) {
    var m = v.magnitude
    var l: [UInt32] = []
    while m > 0 {
      l.append(UInt32(m % UInt(JSBigInt.base)))
      m /= UInt(JSBigInt.base)
    }
    self.init(limbs: l, negative: v < 0)
  }

  /// `BigInt(s)` (StringToBigInt): surrounding JS whitespace ignored, "" → 0, decimal with an optional sign, or
  /// 0x/0o/0b without one. Throws like JS: `Cannot convert x to a BigInt`.
  public init(parsing s: String) throws {
    let t = Array(jsTrim(s).utf8)
    if t.isEmpty {
      self = .zero
      return
    }
    var radix: UInt64 = 10
    var i = 0
    var neg = false
    if t.count > 2 && t[0] == 0x30 {
      switch t[1] {
      case 0x78, 0x58: radix = 16
      case 0x6F, 0x4F: radix = 8
      case 0x62, 0x42: radix = 2
      default: break
      }
      if radix != 10 { i = 2 }
    }
    if radix == 10 && (t[0] == 0x2B || t[0] == 0x2D) {
      neg = t[0] == 0x2D
      i = 1
    }
    guard i < t.count else { throw JSBigIntError(message: "Cannot convert \(s) to a BigInt") }
    var acc = JSBigInt.zero
    for c in t[i...] {
      let d: UInt64
      switch c {
      case 0x30...0x39: d = UInt64(c - 0x30)
      case 0x61...0x66: d = UInt64(c - 0x61 + 10)
      case 0x41...0x46: d = UInt64(c - 0x41 + 10)
      default: throw JSBigIntError(message: "Cannot convert \(s) to a BigInt")
      }
      guard d < radix else { throw JSBigIntError(message: "Cannot convert \(s) to a BigInt") }
      acc = acc.mulAdd(radix, d)
    }
    self.init(limbs: acc.limbs, negative: neg)
  }

  private func mulAdd(_ m: UInt64, _ a: UInt64) -> JSBigInt {
    var out: [UInt32] = []
    var carry = a
    for l in limbs {
      let v = UInt64(l) * m + carry
      out.append(UInt32(v % JSBigInt.base))
      carry = v / JSBigInt.base
    }
    while carry > 0 {
      out.append(UInt32(carry % JSBigInt.base))
      carry /= JSBigInt.base
    }
    return JSBigInt(limbs: out, negative: false)
  }

  private static func cmpMag(_ a: [UInt32], _ b: [UInt32]) -> Int {
    if a.count != b.count { return a.count < b.count ? -1 : 1 }
    for i in stride(from: a.count - 1, through: 0, by: -1) where a[i] != b[i] { return a[i] < b[i] ? -1 : 1 }
    return 0
  }

  private static func addMag(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
    var out: [UInt32] = []
    var carry: UInt64 = 0
    for i in 0..<max(a.count, b.count) {
      let v = UInt64(i < a.count ? a[i] : 0) + UInt64(i < b.count ? b[i] : 0) + carry
      out.append(UInt32(v % base))
      carry = v / base
    }
    if carry > 0 { out.append(UInt32(carry)) }
    return out
  }

  /// |a| - |b| with |a| >= |b|.
  private static func subMag(_ a: [UInt32], _ b: [UInt32]) -> [UInt32] {
    var out: [UInt32] = []
    var borrow: Int64 = 0
    for i in 0..<a.count {
      var v = Int64(a[i]) - Int64(i < b.count ? b[i] : 0) - borrow
      borrow = 0
      if v < 0 {
        v += Int64(base)
        borrow = 1
      }
      out.append(UInt32(v))
    }
    return out
  }

  public static func + (a: JSBigInt, b: JSBigInt) -> JSBigInt {
    if a.negative == b.negative { return JSBigInt(limbs: addMag(a.limbs, b.limbs), negative: a.negative) }
    let c = cmpMag(a.limbs, b.limbs)
    if c == 0 { return .zero }
    return c > 0
      ? JSBigInt(limbs: subMag(a.limbs, b.limbs), negative: a.negative)
      : JSBigInt(limbs: subMag(b.limbs, a.limbs), negative: b.negative)
  }

  public static prefix func - (a: JSBigInt) -> JSBigInt { JSBigInt(limbs: a.limbs, negative: !a.negative) }
  public static func - (a: JSBigInt, b: JSBigInt) -> JSBigInt { a + (-b) }

  public static func < (a: JSBigInt, b: JSBigInt) -> Bool {
    if a.negative != b.negative { return a.negative }
    let c = cmpMag(a.limbs, b.limbs)
    return a.negative ? c > 0 : c < 0
  }

  /// `.toString()`: decimal, "-" for negatives.
  public var description: String {
    guard let top = limbs.last else { return "0" }
    var s = (negative ? "-" : "") + String(top)
    for l in limbs.dropLast().reversed() {
      let d = String(l)
      s += String(repeating: "0", count: 9 - d.count) + d
    }
    return s
  }
}

/// `(BigInt(a) + BigInt(b)).toString()`.
public func jsBigIntAdd(_ a: String, _ b: String) throws -> String {
  (try JSBigInt(parsing: a) + JSBigInt(parsing: b)).description
}
