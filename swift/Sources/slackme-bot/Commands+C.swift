// Agent C's subcommands (the core): run (the poll loop, the default), ask, sync-repos, probe; canary (wave 2, S3).
// run, ask, probe and canary start only with an explicitly named data root (main.swift / LaunchArgs).
import Foundation
import SlackMeCore
import SlackMeKit

/// The composition root (SlackMeCore BotAssembly, wave 2): every concrete part built once from the loaded config —
/// B's transport + self-check (one guard path, one version gate), A's RoleRouter, F's pack, D's knowledge, E's review
/// worker — after the takeover, as poll.ts did.
let assembly = BotAssembly()
let makeBotParts: BotPartsFactory = assembly.factory

let commandsC: [BotCommand] = [
  BotCommand(name: "run", usage: "the bot (default) [--data-root <dir>]") { ctx in
    await PollLoop.main(paths: ctx.paths, env: ctx.env, makeParts: makeBotParts)
  },
  BotCommand(name: "ask", usage: #"ask "질문" — answer one question as the bot would (prints, posts nothing)"#) { ctx in
    await runAsk(ctx, makeBotParts)
  },
  BotCommand(name: "sync-repos", usage: "clone or fast-forward the configured repos") { ctx in
    await runSyncRepos(ctx)
  },
  BotCommand(name: "probe", usage: "the leak probe (what can the sandboxed answer run see?)") { ctx in
    await runProbe(ctx, makeBotParts)
  },
  BotCommand(name: "canary", usage: "both guard gates once: PASS/FAIL per gate and the claude version [--data-root <dir>]") { ctx in
    await runCanary(ctx)
  },
]

/// Review S3: the hook gate and (connector) the post gate, verified now. Their canaries run only for a claude version
/// not passed yet; the result lands in the data root's state as the bot's own checks would.
@BotActor
private func runCanary(_ ctx: CommandContext) async -> Int32 {
  guard let cfg = loadConfig(ctx) else { return 1 }
  let info = await assembly.packDescribe(ctx.paths)  // the connector canary's env strips the pack's stripEnv too
  let checks = await assembly.gateChecks(cfg: cfg, paths: ctx.paths, env: ctx.env, pack: info)
  return emit(CoreCommands.canary(checks, webapi: cfg.backends.slack == .webapi))
}

@BotActor
private func runAsk(_ ctx: CommandContext, _ make: BotPartsFactory) async -> Int32 {
  guard let cfg = loadConfig(ctx) else { return 1 }
  do {
    let parts = try await make(cfg, ctx.paths, ctx.env)
    let repos = parts.repos ?? RepoSyncer(paths: ctx.paths, childEnv: ChildEnvs.connector(env: ctx.env, stripEnv: parts.pack.info.stripEnv))
    return emit(await CoreCommands.ask(ctx.args, cfg: cfg, env: ctx.env, parts: parts, repos: repos))
  } catch {
    return emit(CoreCommands.Printed(stderr: jsMessage(error) + "\n", code: 1))
  }
}

@BotActor
private func runProbe(_ ctx: CommandContext, _ make: BotPartsFactory) async -> Int32 {
  guard let cfg = loadConfig(ctx) else { return 1 }
  do {
    let parts = try await make(cfg, ctx.paths, ctx.env)
    return emit(await CoreCommands.probe(env: ctx.env, engine: parts.answer))
  } catch {
    return emit(CoreCommands.Printed(stderr: jsMessage(error) + "\n", code: 1))
  }
}

@BotActor
private func runSyncRepos(_ ctx: CommandContext) async -> Int32 {
  guard let cfg = loadConfig(ctx) else { return 1 }
  // git/gh get the connector env, minus the pack's stripEnv fragments too.
  let strip = (await assembly.packDescribe(ctx.paths)).stripEnv
  let repos = RepoSyncer(paths: ctx.paths, childEnv: ChildEnvs.connector(env: ctx.env, stripEnv: strip))
  return emit(await CoreCommands.syncRepos(cfg: cfg, repos: repos))
}

private func loadConfig(_ ctx: CommandContext) -> Config? {
  do {
    return try ConfigLoader.load(file: ctx.paths.configFile)
  } catch {
    FileHandle.standardError.write(Data((jsMessage(error) + "\n").utf8))
    return nil
  }
}

private func emit(_ p: CoreCommands.Printed) -> Int32 {
  if !p.stdout.isEmpty { FileHandle.standardOutput.write(Data(p.stdout.utf8)) }
  if !p.stderr.isEmpty { FileHandle.standardError.write(Data(p.stderr.utf8)) }
  return p.code
}
