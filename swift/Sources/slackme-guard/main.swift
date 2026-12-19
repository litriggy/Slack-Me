// `slackme-guard send|docs|site|site-result|review-bash|session-event|session-start|verify` — the Claude Code hooks the
// bot hands to its `claude` runs (plan §1, §4), the global session capture (§11.B), the knowledge folder's pointer
// (`session-start`, private/knowledge-hub §3.3) and the hook canary's hook (`verify`: logs MATCH/MISMATCH for its nonce
// under its own --data-root, always exit 2). Never loads the pack. Every guard fails closed (exit 2 on any error, unknown
// tool or mismatch); `session-event` and `site-result` always exit 0 and print nothing; `session-start` always exits 0
// and prints at most one JSON object on stdout, so it is dispatched here, before GuardCLI (whose outcomes have no stdout).
import SlackMeGuards

if CommandLine.arguments.count > 1, CommandLine.arguments[1] == SessionStart.sub { SessionStart.main() }
GuardCLI.main()
