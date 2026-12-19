// K (private/knowledge-hub): a FAKE ~/.claude/settings.json with the SAME SHAPE as the owner's real file on
// 2026-12-16 (keys and hook structure copied, every value fake): SessionStart already holds two foreign groups — one
// with a matcher, one without — and SessionEnd / PreCompact each hold exactly the bot's session-event entry.
enum ClaudeHooksRealShapeFixture {
  static let guardPath = "/Users/FAKE/slackme-data/swift/.build/arm64-apple-macosx/release/slackme-guard"
  static let dataRoot = "/Users/FAKE/slackme-data"
  static var sessionEventCommand: String { "'\(guardPath)' session-event --data-root '\(dataRoot)' || true" }

  static var json: String {
    """
    {
      "advisorModel": "FAKE-model",
      "agentPushNotifEnabled": true,
      "autoMode": {"FAKE": true},
      "effortLevel": "high",
      "enabledPlugins": {"FAKE-plugin@FAKE": true},
      "env": {"FAKE_ENV": "FAKE-value"},
      "extraKnownMarketplaces": {"FAKE": {"source": {"source": "github", "repo": "FAKE/FAKE"}}},
      "hooks": {
        "SessionStart": [
          {"matcher": "^(startup|resume|clear|compact|fork)$", "hooks": [{"type": "command", "command": "FAKE-session-restore.sh", "timeout": 10}]},
          {"hooks": [{"type": "command", "command": "FAKE-rex-hook --session-start", "timeout": 5}]}
        ],
        "SessionEnd": [
          {"hooks": [{"type": "command", "command": "\(sessionEventCommand.replacingOccurrences(of: "\"", with: "\\\""))", "timeout": 5}]}
        ],
        "PreCompact": [
          {"hooks": [{"type": "command", "command": "\(sessionEventCommand.replacingOccurrences(of: "\"", with: "\\\""))", "timeout": 5}]}
        ]
      },
      "model": "FAKE-model",
      "modelSettings": {"FAKE": 1},
      "skipWorkflowUsageWarning": true,
      "statusLine": {"type": "command", "command": "FAKE-statusline"},
      "switchModelsOnFlag": false,
      "teammateMode": "FAKE",
      "theme": "dark",
      "tui": {"FAKE": true},
      "voice": {"FAKE": true},
      "voiceEnabled": false
    }
    """
  }
}
