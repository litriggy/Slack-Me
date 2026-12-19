// SlackMeKit: the foundation every other module builds on: paths, config, state files, logging, processes, persona and
// prompts, fixed texts, egress checks, records and the contracts the other modules implement.
@_exported import JSCompat

/// The one actor all bot logic and the synchronous JSON stores run on. TS relies on no interleaving between awaits
/// (SeenSet claims, the shared in-flight repo sync, the running flag, exactHandled); putting that state on one global
/// actor keeps the same guarantee. Suspend only where TS awaits: child processes, HTTP, pack calls.
///
///     @BotActor final class Core { … }          @BotActor func tick() async throws { … }
@globalActor
public actor BotActor {
  public static let shared = BotActor()
}
