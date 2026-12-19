import SlackMeKit

/// The PR review stages' argv (review.ts agyArgs, codeReviewArgs, verifyArgs), byte for byte (vectors llm-review).
/// Each takes what ReviewStageRequest carries instead of the config: the prompt, the model, the time limit, the extra
/// dir, the system prompt and the hook settings.
public enum ReviewArgs {
  /// review.ts AGY_SCHEMA (JSON.stringify of the stage-A output schema).
  public static let agySchema =
    #"{"type":"object","properties":{"reviewed_files":{"type":"array","items":{"type":"string"}},"findings":{"type":"array","items":{"type":"object","properties":{"path":{"type":"string"},"line":{"type":"integer"},"severity":{"type":"string","enum":["blocking","major","minor"]},"title":{"type":"string"},"failure_scenario":{"type":"string"},"evidence":{"type":"string"}},"required":["path","severity","title","failure_scenario"]}}},"required":["reviewed_files","findings"]}"#

  static let noMCP = #"{"mcpServers":{}}"#

  /// Stage A, agyArgs(cfg, prompt, addDir): plan mode (no edits) + sandbox (restricted terminal), the prompt ON ARGV,
  /// JSON with the schema, `--print-timeout <cfg.review.timeoutMin * 60>s` (`timeoutSec` here), `--add-dir` only for a
  /// non-empty dir. `schema` defaults to AGY_SCHEMA.
  public static func agy(prompt: String, model: String, timeoutSec: String, addDir: String?, schema: String = agySchema) -> [String] {
    var args = ["-p", prompt, "--model", model, "--mode", "plan", "--sandbox", "--output-format", "json", "--json-schema", schema]
    args += ["--print-timeout", "\(timeoutSec)s"]
    if let addDir, !addDir.isEmpty { args += ["--add-dir", addDir] }
    return args
  }

  /// Stage B, codeReviewArgs(cfg, prompt): reads scoped to cwd (the PR checkout), Bash = read-only git through the
  /// review-bash guard hook (`settings` = HookCommand.settingsJSON of that guard), no subagents, the prompt ON ARGV.
  public static func codeReview(prompt: String, model: String, settings: String) -> [String] {
    [
      "-p", prompt,
      "--model", model, "--output-format", "json", "--permission-mode", "dontAsk",
      "--allowedTools", "Read(./**)", "Grep(./**)", "Glob(./**)", "Skill",
      "Bash(git:*)", "Bash(head:*)", "Bash(tail:*)", "Bash(sed:*)", "Bash(grep:*)", "Bash(wc:*)", "Bash(sort:*)", "Bash(uniq:*)", "Bash(cut:*)", "Bash(tr:*)",
      "--disallowedTools", "Write", "Edit", "MultiEdit", "NotebookEdit", "WebFetch", "WebSearch", "Monitor", "Agent", "Task",
      "--strict-mcp-config", "--mcp-config", noMCP, "--settings", settings,
      "--setting-sources", "project", "--no-session-persistence",
    ]
  }

  /// Stage C, verifyArgs(cfg): the choke point — reads scoped to cwd (the job dir), no Bash, no MCP, no network, the
  /// system prompt (VERIFY_SYSTEM, E's) appended; the prompt goes on stdin. No --settings, so no hooks.
  public static func verify(model: String, system: String) -> [String] {
    [
      "-p", "--model", model, "--output-format", "json", "--permission-mode", "dontAsk",
      "--append-system-prompt", system,
      "--allowedTools", "Read(./**)", "Grep(./**)", "Glob(./**)",
      "--disallowedTools", "Bash", "Write", "Edit", "MultiEdit", "NotebookEdit", "WebFetch", "WebSearch", "Agent", "Task", "Skill", "Monitor",
      "--strict-mcp-config", "--mcp-config", noMCP, "--setting-sources", "project", "--no-session-persistence",
    ]
  }
}
