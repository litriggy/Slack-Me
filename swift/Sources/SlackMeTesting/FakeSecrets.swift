// Credential-shaped values for tests, built at run time: no source line holds one (the push gate scans the sources).
// Each is exactly at its shape's length floor (Egress.shapes), so one character less is no shape.

public enum FakeSecrets {
  static func rep(_ s: String, _ n: Int) -> String { String(repeating: s, count: n) }
  /// A Slack bot token (xoxb-…).
  public static var slack: String { ["xo", "xb-"].joined() + "123456789012-" + rep("A1", 8) }
  /// A Slack refresh token (xoxe-…).
  public static var slackRefresh: String { ["xo", "xe-"].joined() + rep("B2", 5) }
  /// A Slack app-level token (xapp-…).
  public static var app: String { ["xa", "pp-"].joined() + rep("C3", 5) }
  /// An Anthropic key: 16 characters after the prefix.
  public static var anthropic: String { ["sk", "-ant-"].joined() + rep("d4", 8) }
  /// A GitHub token of `kind` p, o, u, s or r: 30 characters after the prefix.
  public static func github(_ kind: Character) -> String { "gh\(kind)_" + rep("E5", 15) }
  /// A fine-grained GitHub token: 20 characters after the prefix.
  public static var githubPat: String { ["github", "_pat_"].joined() + rep("F6", 10) }
  /// An AWS access key id: 16 characters after the prefix.
  public static var aws: String { ["AK", "IA"].joined() + rep("G7", 8) }
  /// Every shape above.
  public static var all: [String] { [slack, slackRefresh, app, anthropic] + "pousr".map(github) + [githubPat, aws] }
  /// A private key's first line: `kind` is e.g. "RSA PRIVATE KEY" or "PGP PRIVATE KEY BLOCK".
  public static func pemHeader(_ kind: String) -> String { ["-----", "BEGIN ", kind, "-----"].joined() }
  /// A private key's last line.
  public static func pemFooter(_ kind: String) -> String { ["-----", "END ", kind, "-----"].joined() }
}
