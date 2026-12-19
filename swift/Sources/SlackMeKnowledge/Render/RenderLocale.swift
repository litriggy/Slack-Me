import Foundation
import SlackMeKit

extension Render {
  /// `a.localeCompare(b)` (review-tour.ts: findings of one severity ordered by path) → -1, 0 or 1. V8 compares with
  /// an ICU collator for its default locale; Foundation's locale comparison gives the same order for every pair in the
  /// render-locale vectors (en-US over paths, punctuation, digits, case, accents NFC/NFD, Hangul, fullwidth, emoji;
  /// ko over Hangul, Han and Latin).
  public static func localeCompare(_ a: String, _ b: String, locale: Locale) -> Int {
    switch a.compare(b, options: [], range: nil, locale: locale) {
    case .orderedAscending: -1
    case .orderedSame: 0
    case .orderedDescending: 1
    }
  }

  /// The collation locale V8 uses by default, as node 24 on macOS was observed to pick it (hand-checked, not vectored):
  /// LANG decides when it is set ("ko_KR.UTF-8" → ko_KR; "", C, C.UTF-8, POSIX → en-US); a locale named in LC_ALL or
  /// LC_MESSAGES counts only without LANG; LC_ALL set to "", C or POSIX makes the language undetermined (root collation,
  /// the same order as en-US). Unset everything: en-US.
  public static func collationLocale(env: [String: String]) -> Locale {
    func language(_ v: String?) -> String? {
      guard var id = v, !id.isEmpty else { return nil }
      if let cut = id.firstIndex(where: { $0 == "." || $0 == "@" }) { id = String(id[..<cut]) }
      return id.isEmpty || id == "C" || id == "POSIX" ? nil : id
    }
    let root = Locale(identifier: "en_US")
    if let all = env["LC_ALL"], language(all) == nil { return root }
    if let lang = env["LANG"] { return language(lang).map(Locale.init(identifier:)) ?? root }
    for k in ["LC_ALL", "LC_MESSAGES"] { if let id = language(env[k]) { return Locale(identifier: id) } }
    return root
  }
}
