// SlackMeLLM (agent A). Claude is the main model (owner, plan §10 answer 11): one LLMBackend, ClaudeBackend, plus
// today's agy call for review stage A. codex and agy as general backends are detection only (`doctor` →
// state/backends.json): nothing here runs them as a general backend, and there is no Gemini CLI anywhere (plan §10
// answer 2). Every child goes through ProcessRunner with an environment built by ChildEnvs.
//
//   ClaudeArgs      claude.ts buildClaudeArgs, byte for byte (vectors llm-args), + the Swift-only --json-schema
//   ClaudeBackend   the LLMBackend for claude (runClaude's cwd, stdin, timeout and error texts)
//   ReviewArgs      review.ts agyArgs / codeReviewArgs / verifyArgs, byte for byte (vectors llm-review)
//   ReviewStages    the ReviewEngine for the three PR review stages, exactly as ReviewStage's doc pins them (SEAMS L3)
//   RoleRouter      role → backend from config backends.roles on RoleEligibility: refuses, never falls back
//   Detect          claude/codex/agy detection, versions and login state (`doctor`, state/backends.json)
import SlackMeKit

/// Agent A's module namespace (the public API is in the types listed above).
public enum LLM {
  /// A run's time limit as TS prints `${timeoutSec}`: whole seconds, else JS's number text.
  static func seconds(_ d: Duration) -> String {
    let (s, atto) = d.components
    return atto == 0 ? "\(s)" : jsNumberToString(Double(s) + Double(atto) / 1e18)
  }
}
