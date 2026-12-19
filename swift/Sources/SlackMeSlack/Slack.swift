// SlackMeSlack — the two Slack transports (plan §4). Both conform to Kit's SlackReader / SlackPoster, read markdown
// (.markdown), post only a SealedPost they are given (posters NEVER seal: C seals once, right before `post`, SEAMS L4),
// and share Kit's Permalink checks.
//
//   (a) claude.ai connector (default): one `claude -p` run per read/post with the poster model and one Slack tool
//       (mcpfetch.ts, poster.ts — prompts and argv byte-identical, env = ChildEnvs.connector), the send guard as the
//       run's PreToolUse hook (HookCommand), cwd an empty state/mcp. The poster asks ClaudeVersionGate before every
//       LIVE post (SEAMS L5) and withholds the post when the installed claude has not passed the canary.
//   (b) Slack Web API with the owner's user token (xoxp-, SLACK_USER_TOKEN): search.messages, conversations.replies /
//       history, reactions.get, users.info (cached), chat.postMessage with markdown_text; 429 → wait Retry-After;
//       SendPolicy in-process on the exact bytes right before the HTTP call.
import SlackMeGuards
import SlackMeKit
import SlackMeLLM

public enum Slack {
  /// The transport the config selects (backends.slack): connector (default) or webapi.
  public static func transport(_ cfg: Config) -> Config.SlackTransport { cfg.backends.slack }
}
