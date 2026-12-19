import Foundation

/// The exact environments model children get (vectors check both against the TS functions).
public enum ChildEnvs {
  /// claude.ts sandboxEnv(): an empty HOME (<dataRoot>/.claude-home) for sandboxed `claude` runs — no shell rc, no
  /// auto-memory, nothing personal from $HOME — and auth only from ANTHROPIC_API_KEY / CLAUDE_CODE_OAUTH_TOKEN /
  /// ANTHROPIC_BASE_URL. Creates .claude-home/.claude (700) and .claude-home/tmp, as TS does.
  public static func sandbox(paths: Paths, env: BotEnv) -> [String: String] {
    let home = paths.sandboxHome
    let config = JSPath.join(home, ".claude")
    try? FS.mkdirp(config, mode: 0o700)
    let tmp = JSPath.join(home, "tmp")
    var e: [String: String] = [
      "HOME": home,
      "CLAUDE_CONFIG_DIR": config,
      "LANG": env["LANG"] ?? "en_US.UTF-8",
      "TMPDIR": tmp,
      "DISABLE_AUTOUPDATER": "1",
      "DISABLE_TELEMETRY": "1",
      "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1",
    ]
    if let p = env["PATH"] { e["PATH"] = p }  // TS: PATH: process.env.PATH (undefined → not passed)
    try? FS.mkdirp(tmp)
    for k in ["ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_BASE_URL"] {
      if let v = env[k], !v.isEmpty { e[k] = v }
    }
    return e
  }

  /// The env every bot `claude` run gets (Swift only). With a token or an API key in the bot's env: `sandbox`, byte for
  /// byte. Without one (login mode: the bot's own `claude auth login`, `slackme-bot onboard login`): the same, except
  /// that HOME stays the owner's home. macOS keeps a claude.ai login in the owner's login keychain, which an empty HOME
  /// cannot reach (claude then fails to store or find it). CLAUDE_CONFIG_DIR still points into the sandbox, so the
  /// bot's settings, memory and keychain item (claude names the item per config dir) stay apart from the owner's own
  /// Claude Code, and nothing else of the owner's environment crosses over.
  public static func bot(paths: Paths, env: BotEnv) -> [String: String] {
    var e = sandbox(paths: paths, env: env)
    let hasAuth = ["ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN"].contains { !(env[$0] ?? "").isEmpty }
    if !hasAuth { e["HOME"] = env["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory() }
    return e
  }

  /// The core's strip list (connector-env.ts STRIP), before the pack's `stripEnv` fragments.
  public static let connectorStrip = ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "SLACK_", "SIGNER_", "PRIVATE_TERMS"]

  /// connector-env.ts connectorEnv(extra): the bot's environment minus every key matching
  /// ^(CLAUDE_CODE_OAUTH_TOKEN|ANTHROPIC_API_KEY|ANTHROPIC_AUTH_TOKEN|SLACK_|SIGNER_|PRIVATE_TERMS|<pack stripEnv>), then
  /// `extra`. The claude.ai Slack connector only works under the normal login (a token in env hides it), and no
  /// secret the bot holds reaches the child. Also the env of every gh/git child. A pack fragment that does not compile
  /// strips EVERYTHING (TS would fail to load; fail closed).
  public static func connector(env: BotEnv, stripEnv: [String] = [], extra: [String: String] = [:]) -> [String: String] {
    guard let strip = try? JSRegex(compiling: "^(" + (connectorStrip + stripEnv).joined(separator: "|") + ")") else { return extra }
    var e: [String: String] = [:]
    for (k, v) in env.vars where !strip.test(k) { e[k] = v }
    for (k, v) in extra { e[k] = v }
    return e
  }
}

/// The `claude` executable the bot runs (Swift-only config backends.bins.claude, else "claude" on the child's PATH).
public enum ClaudeCLI {
  public static func executable(_ cfg: Config, home: String = NSHomeDirectory()) -> String {
    let bin = jsTrim(cfg.backends.bins.claude ?? "")
    return bin.isEmpty ? "claude" : expandHome(bin, home: home)
  }
}
