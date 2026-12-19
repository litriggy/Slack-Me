/// The last gates on outgoing text (answer.ts redact/containsPrivateTerm/privateTerms, review-guard.ts
/// egressProblem/sha, review.ts knownSecrets). Pure; byte-identical to TS (vectors).
public enum Egress {
  private static let slackToken = JSRegex("xox[abposr]-[A-Za-z0-9-]{10,}", "g")
  private static let appToken = JSRegex("xapp-[A-Za-z0-9-]{10,}", "g")
  private static let hexPrefix = JSRegex("^0x")
  private static let pem = JSRegex("-----BEGIN [A-Z ]*PRIVATE KEY-----")
  private static let tokenShapes = JSRegex(
    #"\b(xox[abposr]-[A-Za-z0-9-]{10,}|xapp-[A-Za-z0-9-]{10,}|sk-ant-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|AKIA[0-9A-Z]{16})"#)
  private static let secretName = JSRegex("TOKEN|SECRET|PASSWORD|API_KEY")

  /// `redact(s, secrets)`: Slack token shapes → "[redacted]", then every known secret (without 0x, 16+ chars).
  public static func redact(_ s: String, secrets: [String] = []) -> String {
    var out = appToken.replace(slackToken.replace(s, with: "[redacted]"), with: "[redacted]")
    for sec in secrets {
      let bare = hexPrefix.replace(sec, with: "")
      if jsLength(bare) >= 16 { out = jsSplit(out, bare).joined(separator: "[redacted]") }
    }
    return out
  }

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
    if pem.test(text) { return "pem-private-key" }
    if tokenShapes.test(text) { return "token-pattern" }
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
