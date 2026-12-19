// A JSON value with JavaScript object semantics: property order as JS keeps it (array-index keys first in ascending
// numeric order, then every other key in insertion order) and keys/strings compared by code units (JS ===), never by
// Swift's canonical equivalence (Swift == treats "é" and "e\u{301}" as equal; JS does not).

/// A string used as a JS property key or set member: equal only when the code units are equal (JS ===).
/// Swift `String ==` and `Set<String>` use canonical equivalence; use `JSKey` wherever JS keeps NFC and NFD apart.
public struct JSKey: Hashable, Sendable, Comparable, CustomStringConvertible {
  public let string: String
  public init(_ string: String) { self.string = string }
  public static func == (a: JSKey, b: JSKey) -> Bool { jsStrictEquals(a.string, b.string) }
  public func hash(into h: inout Hasher) {
    var n = 0
    for b in string.utf8 {
      h.combine(b)
      n += 1
    }
    h.combine(n)
  }
  /// JS `<` on strings: UTF-16 code unit order.
  public static func < (a: JSKey, b: JSKey) -> Bool { jsCompare(a.string, b.string) < 0 }
  public var description: String { string }
}

/// JS `a === b` for strings: the same code units.
@inlinable public func jsStrictEquals(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

public enum JSONValue: Sendable, Equatable, CustomStringConvertible {
  case null
  case bool(Bool)
  /// A JS number (IEEE double). Integers above 2^53 lose precision exactly as in JS.
  case number(Double)
  case string(String)
  case array([JSONValue])
  case object(JSObject)

  public static func == (a: JSONValue, b: JSONValue) -> Bool {
    switch (a, b) {
    case (.null, .null): return true
    case let (.bool(x), .bool(y)): return x == y
    case let (.number(x), .number(y)): return x == y
    case let (.string(x), .string(y)): return jsStrictEquals(x, y)
    case let (.array(x), .array(y)): return x == y
    case let (.object(x), .object(y)): return x == y
    default: return false
    }
  }

  /// `JSON.stringify(value)`.
  public var description: String { JSONWriter.stringify(self) }

  public var stringValue: String? { if case let .string(s) = self { return s } else { return nil } }
  public var numberValue: Double? { if case let .number(n) = self { return n } else { return nil } }
  public var boolValue: Bool? { if case let .bool(b) = self { return b } else { return nil } }
  public var arrayValue: [JSONValue]? { if case let .array(a) = self { return a } else { return nil } }
  public var objectValue: JSObject? { if case let .object(o) = self { return o } else { return nil } }
  public var isNull: Bool { if case .null = self { return true } else { return false } }

  /// An integer value (a JS number with no fraction, within Int range).
  public var intValue: Int? {
    guard case let .number(n) = self, n.rounded(.towardZero) == n, abs(n) < 9.3e18 else { return nil }
    return Int(n)
  }

  /// Member access that yields nil for non-objects (JS `v?.[key]`).
  public subscript(key: String) -> JSONValue? {
    if case let .object(o) = self { return o[key] }
    return nil
  }

  /// `typeof`-style name as zod reports it: "string", "number", "boolean", "null", "array", "object".
  public var zodTypeName: String {
    switch self {
    case .null: return "null"
    case .bool: return "boolean"
    case .number: return "number"
    case .string: return "string"
    case .array: return "array"
    case .object: return "object"
    }
  }
}

extension JSONValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
  ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
  public init(nilLiteral: ()) { self = .null }
  public init(booleanLiteral value: Bool) { self = .bool(value) }
  public init(integerLiteral value: Int) { self = .number(Double(value)) }
  public init(floatLiteral value: Double) { self = .number(value) }
  public init(stringLiteral value: String) { self = .string(value) }
  public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
  public init(dictionaryLiteral elements: (String, JSONValue)...) {
    var o = JSObject()
    for (k, v) in elements { o[k] = v }
    self = .object(o)
  }
}

/// A JS plain object built from JSON: own enumerable string keys in JS order.
public struct JSObject: Sendable, Equatable, Sequence, ExpressibleByDictionaryLiteral {
  /// Array-index keys ("0", "1", "42" — canonical integers below 2^32-1), kept sorted: JS enumerates them first.
  private var indexKeys: [UInt32] = []
  /// Every other key, in insertion order.
  private var namedKeys: [String] = []
  private var storage: [JSKey: JSONValue] = [:]

  public init() {}
  public init(dictionaryLiteral elements: (String, JSONValue)...) {
    for (k, v) in elements { self[k] = v }
  }
  /// Builds an object from pairs in order (a later duplicate key replaces the value but keeps the first position).
  public init(_ pairs: [(String, JSONValue)]) {
    for (k, v) in pairs { self[k] = v }
  }

  public var count: Int { storage.count }
  public var isEmpty: Bool { storage.isEmpty }

  /// Keys in JS enumeration order (`Object.keys`).
  public var keys: [String] { indexKeys.map { String($0) } + namedKeys }
  public var values: [JSONValue] { keys.map { storage[JSKey($0)]! } }

  public func contains(_ key: String) -> Bool { storage[JSKey(key)] != nil }

  /// Get, set (a new key is added in JS order; an existing key keeps its position) or delete (assign nil).
  public subscript(key: String) -> JSONValue? {
    get { storage[JSKey(key)] }
    set {
      let k = JSKey(key)
      if let v = newValue {
        if storage.updateValue(v, forKey: k) == nil { insertKey(key) }
      } else if storage.removeValue(forKey: k) != nil {
        removeKey(key)
      }
    }
  }

  @discardableResult
  public mutating func removeValue(forKey key: String) -> JSONValue? {
    let old = self[key]
    self[key] = nil
    return old
  }

  private mutating func insertKey(_ key: String) {
    if let i = JSObject.arrayIndex(key) {
      var lo = 0
      var hi = indexKeys.count
      while lo < hi {
        let mid = (lo + hi) / 2
        if indexKeys[mid] < i { lo = mid + 1 } else { hi = mid }
      }
      indexKeys.insert(i, at: lo)
    } else {
      namedKeys.append(key)
    }
  }

  private mutating func removeKey(_ key: String) {
    if let i = JSObject.arrayIndex(key) {
      if let p = indexKeys.firstIndex(of: i) { indexKeys.remove(at: p) }
    } else if let p = namedKeys.firstIndex(where: { jsStrictEquals($0, key) }) {
      namedKeys.remove(at: p)
    }
  }

  /// A JS array index: the canonical decimal form of an integer in 0 ..< 2^32-1 ("0", "7", not "07", "-1", "1.0").
  public static func arrayIndex(_ key: String) -> UInt32? {
    let u = Array(key.utf8)
    guard !u.isEmpty, u.count <= 10 else { return nil }
    if u.count > 1 && u[0] == 0x30 { return nil }
    var n: UInt64 = 0
    for c in u {
      guard c >= 0x30 && c <= 0x39 else { return nil }
      n = n * 10 + UInt64(c - 0x30)
    }
    return n < 4_294_967_295 ? UInt32(n) : nil
  }

  public func makeIterator() -> IndexingIterator<[(key: String, value: JSONValue)]> {
    keys.map { (key: $0, value: storage[JSKey($0)]!) }.makeIterator()
  }

  /// Same keys in the same order with equal values.
  public static func == (a: JSObject, b: JSObject) -> Bool {
    let ka = a.keys
    let kb = b.keys
    guard ka.count == kb.count else { return false }
    for (x, y) in zip(ka, kb) {
      guard jsStrictEquals(x, y), a.storage[JSKey(x)] == b.storage[JSKey(y)] else { return false }
    }
    return true
  }
}

extension Optional where Wrapped == JSONValue {
  /// A JSON field as JS `x ?? …` sees it: nil when the key is missing OR the value is null. Use this, never
  /// `{ $0.isNull ? nil : $0 }`: JSONValue is ExpressibleByNilLiteral, so that closure type-checks as JSONValue and
  /// gives `.null` back (wrapped), not nil.
  public var present: JSONValue? {
    guard case let .some(v) = self, !v.isNull else { return .none }
    return .some(v)
  }
}

