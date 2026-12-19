/// The last gates on outgoing text, and the one place that says what looks secret: credential shapes, private key
/// blocks, the bot's own secret values (knownSecrets) and the owner's private terms. Pure.
///
/// - `redact` is what every post goes through (Core.out, then PollLoop.post): it removes what it finds.
/// - `problem` is what must not leave at all (reviews, saved documents, tool output, knowledge lines).
/// - `looksSecret` is what the knowledge notes and owner memory never keep: stricter still, as those files outlive
///   the thread.
/// `problem(redact(x, secrets), secrets, [])` is nil for every x (EgressTests checks it).
public enum Egress {
  /// Credential shapes, the one list. Each length floor is the lowest any earlier list here had. Slack tokens (xox?-,
  /// xapp-), Anthropic keys (sk-ant-), GitHub tokens (ghp_ gho_ ghu_ ghs_ ghr_, github_pat_), AWS access key ids.
  static let shapes =
    #"xox[abeoprs]-[A-Za-z0-9-]{10,}|xapp-[A-Za-z0-9-]{10,}|sk-ant-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}"#
  /// A shape anywhere, even inside a word: what redaction removes (removing too much costs nothing).
  private static let shapeAnywhere = JSRegex("(\(shapes))", "g")
  /// A shape that starts a word: what makes a text refused (a hash or an id with one inside is not).
  private static let shapeWord = JSRegex("\\b(\(shapes))")
  /// A private key's first line: PEM and OpenSSH ("… PRIVATE KEY-----"), PGP ("… PRIVATE KEY BLOCK-----").
  private static let pemHeader = JSRegex("-----BEGIN [A-Z ]*PRIVATE KEY")
  /// A private key block: from its first line through its END line, or to the end of the text when it has none.
  private static let pemBlock = JSRegex(#"-----BEGIN [A-Z ]*PRIVATE KEY[\s\S]*?(-----END [A-Z ]*PRIVATE KEY[A-Z ]*-----|$)"#, "g")
  /// What the knowledge notes and owner memory never keep, besides the shapes: the start of any shape (any case, any
  /// length), a private key's first line, a raw private key assignment, a mnemonic.
  private static let secretMarker = JSRegex(
    #"(xox[abeoprs]-|xapp-|sk-ant-|gh[pousr]_|github_pat_|-----BEGIN [A-Z ]*PRIVATE KEY|private[_ ]?key\s*[:=]\s*0x[0-9a-f]{64}|mnemonic)"#, "i")
  private static let hexPrefix = JSRegex("^0x")
  private static let secretName = JSRegex("TOKEN|SECRET|PASSWORD|API_KEY")

  /// The text with what it shows of a secret replaced by "[redacted]": each known secret first (trimmed, without 0x,
  /// 16+ chars; whole, before a shape inside it could split it), then private key blocks, then the shapes. `found`
  /// names what it replaced, with problem's names, in that order.
  public static func redacting(_ s: String, secrets: [String] = []) -> (text: String, found: [String]) {
    var out = s
    var found: [String] = []
    for sec in secrets {
      let bare = hexPrefix.replace(jsTrim(sec), with: "")
      guard jsLength(bare) >= 16, jsIncludes(out, bare) else { continue }
      out = jsSplit(out, bare).joined(separator: "[redacted]")
      if !found.contains("known-secret") { found.append("known-secret") }
    }
    if pemHeader.test(out) {
      out = pemBlock.replace(out, with: "[redacted]")
      found.append("pem-private-key")
    }
    if shapeAnywhere.test(out) {
      out = shapeAnywhere.replace(out, with: "[redacted]")
      found.append("token-pattern")
    }
    return (out, found)
  }

  /// `redacting(s, secrets).text`.
  public static func redact(_ s: String, secrets: [String] = []) -> String { redacting(s, secrets: secrets).text }

  /// A line the knowledge notes and owner memory must not keep: a shape, or a marker (`secretMarker`).
  public static func looksSecret(_ s: String) -> Bool { secretMarker.test(s) || shapeAnywhere.test(s) }

  /// `containsPrivateTerm(text, terms)`: the first configured term (3+ chars, case-insensitive substring), or nil.
  public static func containsPrivateTerm(_ text: String, terms: [String]) -> String? {
    let t = jsToLowerCase(text)
    for term in terms {
      let k = jsToLowerCase(jsTrim(term))
      if jsLength(k) >= 3 && jsIncludes(t, k) { return term }
    }
    return nil
  }

  /// `privateTerms()`: PRIVATE_TERMS, comma-separated.
  public static func privateTerms(env: BotEnv) -> [String] {
    jsSplit(env["PRIVATE_TERMS"] ?? "", ",").map(jsTrim).filter { !$0.isEmpty }
  }

  /// `egressProblem(text, secrets, privateTerms)`: why an outgoing text must not leave, or nil.
  public static func problem(_ text: String, secrets: [String], privateTerms: [String]) -> String? {
    let t = jsToLowerCase(text)
    for term in privateTerms {
      let k = jsToLowerCase(jsTrim(term))
      if jsLength(k) >= 3 && jsIncludes(t, k) { return "private-term" }
    }
    for s in secrets {
      let bare = hexPrefix.replace(jsTrim(s), with: "")
      if jsLength(bare) >= 16 && jsIncludes(text, bare) { return "known-secret" }
    }
    if pemHeader.test(text) { return "pem-private-key" }
    if shapeWord.test(text) { return "token-pattern" }
    return nil
  }

  /// review-guard.ts `sha(s)`: sha256 hex of the text as is (the outbox digest trims first; this does not).
  public static func sha(_ s: String) -> String { sha256Hex(s) }

  /// review.ts `knownSecrets()`: every env value of 16+ chars whose name says TOKEN/SECRET/PASSWORD/API_KEY, then the
  /// trimmed content of each file a pack names in `secretFileEnvs` (unreadable files skipped). Swift only: such a value
  /// that is no path (not "/…" or "~/…": a tool package's `kind: value` secret) and names no readable file is itself a
  /// known secret.
  public static func knownSecrets(env: BotEnv, secretFileEnvs: [String] = [], home: String = NSHomeDirectoryCompat()) -> [String] {
    var out: [String] = []
    for (k, v) in env.vars.sorted(by: { $0.key < $1.key }) where jsLength(v) >= 16 && secretName.test(k) { out.append(v) }
    for k in secretFileEnvs {
      guard let f = env[k], !f.isEmpty else { continue }
      if let text = try? FS.readText(expandHome(f, home: home)) {
        out.append(jsTrim(text))
      } else if !jsStartsWith(f, "/") && !jsStartsWith(f, "~/") && !out.contains(where: { jsStrictEquals($0, f) }) {
        out.append(f)
      }
    }
    return out
  }
}

import Foundation

/// NSHomeDirectory() (a default argument cannot name Foundation directly in every context).
public func NSHomeDirectoryCompat() -> String { NSHomeDirectory() }
