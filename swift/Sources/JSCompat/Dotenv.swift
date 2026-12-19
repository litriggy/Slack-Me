// dotenv 18.0.10 as config.ts uses it: `dotenv.config({ path, quiet: true })`. The default (non-"fast") parser,
// ported from its regex. DOTENV_CONFIG_FAST / OVERRIDE / ENCODING environment switches are not modelled (the bot
// never sets them).

public enum Dotenv {
  /// dotenv's LINE regex, verbatim (flags "mg").
  static let line = JSRegex(
    #"(?:^|^)\s*(?:export\s+)?([\w.-]+)(?:\s*=\s*?|:\s+?)(\s*'(?:\\'|[^'])*'|\s*"(?:\\"|[^"])*"|\s*`(?:\\`|[^`])*`|[^#\r\n]+)?\s*(?:#.*)?(?:$|$)"#,
    "mg")
  static let newlines = JSRegex(#"\r\n?"#, "mg")
  static let quoted = JSRegex(#"^(['"`])([\s\S]*)\1$"#, "mg")
  static let escN = JSRegex(#"\\n"#, "g")
  static let escR = JSRegex(#"\\r"#, "g")

  /// `dotenv.parse(src)`: key → value in JS object order (a repeated key keeps its first position, last value).
  public static func parse(_ src: String) -> [(key: String, value: String)] {
    let text = newlines.replace(src, with: "\n")
    var out = JSObject()
    for m in line.allMatches(in: text) {
      let key = m[1] ?? ""
      var value = jsTrim(m[2] ?? "")
      let first = jsCharAt(value, 0)
      value = quoted.replace(value, with: "$2")
      if first == "\"" {
        value = escN.replace(value, with: "\n")
        value = escR.replace(value, with: "\r")
      }
      out[key] = .string(value)
    }
    return out.map { ($0.key, $0.value.stringValue ?? "") }
  }

  /// `dotenv.config({ path, quiet: true })` on top of `env`: a key already in `env` (even empty) is kept.
  /// Returns the parsed pairs (dotenv's `parsed`).
  @discardableResult
  public static func populate(_ env: inout [String: String], fileText: String) -> [(key: String, value: String)] {
    let parsed = parse(fileText)
    for (k, v) in parsed where env[k] == nil { env[k] = v }
    return parsed
  }
}
