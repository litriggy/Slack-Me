import Foundation
import SlackMeKit

// Small JS behaviours the two pages need (kept inside the Render namespace: SlackMeKnowledge is shared with agent D).
extension Render {
  /// site.ts / review-tour.ts esc: `String(s ?? "")` with & < > " ' as entities.
  public static func esc(_ s: String) -> String {
    var out = ""
    out.reserveCapacity(s.utf8.count)
    for c in s.unicodeScalars {
      switch c {
      case "&": out += "&amp;"
      case "<": out += "&lt;"
      case ">": out += "&gt;"
      case "\"": out += "&quot;"
      case "'": out += "&#39;"
      default: out.unicodeScalars.append(c)
      }
    }
    return out
  }

  /// `esc(x)` of a JSON value as TS passes one (`String(x ?? "")`: null/undefined → "").
  public static func esc(_ v: JSONValue?) -> String {
    guard let v, !v.isNull else { return "" }
    return esc(jsToString(v))
  }

  static let inlineCode = JSRegex("`([^`\\n]{1,200})`", "g")

  /// review-tour.ts inline: escaped text with `inline code` shown as code (the backtick content is escaped first).
  public static func inline(_ s: String) -> String { inlineCode.replace(esc(s), with: "<code>$1</code>") }

  /// `Number.prototype.toFixed(digits)` (the site's bar widths): JSCompat's jsToFixed (one implementation, vectored).
  public static func toFixed(_ x: Double, _ digits: Int) -> String { jsToFixed(x, digits) }

  /// `arr.slice(start, end)` with JS's negative and out-of-range indexes (start/end may be any number).
  static func slice<T>(_ a: [T], _ start: Double, _ end: Double? = nil) -> [T] {
    let len = Double(a.count)
    func idx(_ v: Double) -> Int {
      let t = v.isNaN ? 0 : v.rounded(.towardZero)
      return Int(t < 0 ? max(len + t, 0) : min(t, len))
    }
    let s = idx(start)
    let e = end.map(idx) ?? a.count
    return s < e ? Array(a[s..<e]) : []
  }

  /// A JS Map with string keys: insertion order, keys compared by code units (SameValueZero), not Swift's ==.
  struct OrderedMap<Value> {
    private(set) var keys: [String] = []
    private var values: [JSKey: Value] = [:]
    subscript(_ k: String) -> Value? {
      get { values[JSKey(k)] }
      set {
        if values[JSKey(k)] == nil, newValue != nil { keys.append(k) }
        if newValue == nil { keys.removeAll { jsStrictEquals($0, k) } }
        values[JSKey(k)] = newValue
      }
    }
    var entries: [(key: String, value: Value)] { keys.map { ($0, values[JSKey($0)]!) } }
  }

  /// Number → string as a JS template prints it.
  static func num(_ x: Double) -> String { jsNumberToString(x) }
  static func num(_ x: Double?) -> String { x.map(jsNumberToString) ?? "" }
}
