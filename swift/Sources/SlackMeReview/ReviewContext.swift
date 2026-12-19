import Foundation
import SlackMeKit

/// Everything the review side reads from its surroundings, built once at start and passed in (never globals): where
/// things live, the bot's environment (children get envs BUILT from it), the clock, the pack's describe (strip list,
/// secret files, texts, approval controls), the persona, the hook binary, and the stores the TS modules shared.
public struct ReviewContext: Sendable {
  public var paths: Paths
  public var env: BotEnv
  public var clock: any Clock
  /// The pack's describe: stripEnv (child envs), secretFileEnvs (egress), texts (reviewRepoLabel), controls (✅/❌).
  public var pack: PackDescription
  /// persona.ts at start: principal (tokens().name / nameI) and the config tokens; renders VERIFY_TEMPLATE.
  public var persona: PersonaContext
  /// slackme-guard (HookCommand.binary(besides: the running executable)).
  public var guardBinary: String
  /// os.homedir(): expandHome, the publisher's transcripts (~/.claude/projects). Tests pass a fixture HOME.
  public var home: String
  /// Review children (gh, git, the Docs writer, the site publisher): killChildren() stops these, nothing else.
  public var children: ChildRegistry
  /// randomUUID().slice(0, 8)
  public var newId: @Sendable () -> String
  public var posted: PostedLog
  public var activity: ActivityLog
  /// Wave 2 (review H2): may a hook-dependent run (the Docs writer, the site publisher) start now, and with which claude
  /// file — the hook gate's canary and the boot self-check (the composition root's hookCheck). Default: no check.
  public var hookCheck: @Sendable () async -> HookClearance

  public init(
    paths: Paths, env: BotEnv, clock: any Clock = SystemClock(), pack: PackDescription = .none, persona: PersonaContext,
    guardBinary: String, home: String = NSHomeDirectory(), children: ChildRegistry = ChildRegistry(),
    newId: @escaping @Sendable () -> String = { String(UUID().uuidString.lowercased().prefix(8)) },
    posted: PostedLog? = nil, activity: ActivityLog? = nil, hookCheck: @escaping @Sendable () async -> HookClearance = { HookClearance() }
  ) {
    self.paths = paths
    self.env = env
    self.clock = clock
    self.pack = pack
    self.persona = persona
    self.guardBinary = guardBinary
    self.home = home
    self.children = children
    self.newId = newId
    self.posted = posted ?? PostedLog(stateDir: paths.stateDir, clock: clock)
    self.activity = activity ?? ActivityLog(stateDir: paths.stateDir, clock: clock)
    self.hookCheck = hookCheck
  }

  public var store: ReviewStore { ReviewStore(stateDir: paths.stateDir) }
  public func nowMs() -> Int { clock.nowMs() }

  /// review.ts knownSecrets(): the bot's own secret values (env tokens, the pack's key files).
  public func knownSecrets() -> [String] { Egress.knownSecrets(env: env, secretFileEnvs: pack.secretFileEnvs, home: home) }
  /// answer.ts privateTerms()
  public func privateTerms() -> [String] { Egress.privateTerms(env: env) }
  /// egressProblem(text, knownSecrets(), privateTerms())
  public func egressProblem(_ text: String) -> String? { Egress.problem(text, secrets: knownSecrets(), privateTerms: privateTerms()) }

  /// connector-env.ts connectorEnv(extra): the env of every gh/git child, the Docs writer and the site publisher.
  public func connectorEnv(_ extra: [String: String] = [:]) -> [String: String] {
    ChildEnvs.connector(env: env, stripEnv: pack.stripEnv, extra: extra)
  }

  /// persona tokens() values ("name", "nameI", …).
  public func token(_ key: String) -> String { Persona.tokens(persona.principal).first { $0.key == key }?.value ?? "" }

  /// review.ts VERIFY_SYSTEM = persona(VERIFY_TEMPLATE).
  public func verifySystem() throws -> String { try persona.render(PromptTemplates.verify) }

  /// state.ts log
  func log(_ scope: String, _ parts: String...) { Log.write(scope, parts) }
}
