// Agent D's subcommands (knowledge). The bodies live in SlackMeKnowledge/KnowledgeCommands.swift; this file only builds
// the collaborators, from the composition root (BotAssembly: the pack's describe, A's text engine, B's readers).
import Foundation
import SlackMeCore
import SlackMeKit
import SlackMeKnowledge

let commandsD: [BotCommand] = [
  BotCommand(name: "history", usage: "export repo history into knowledge/") { c in
    await withKnowledge(c) { k, _ in
      // cli.ts: syncRepos(cfg.repos, cfg.repoMaxAgeSec) first (git/gh with the connector env minus the pack's strip list).
      let repos = RepoSyncer(paths: c.paths, childEnv: ChildEnvs.connector(env: c.env, stripEnv: k.ctx.pack.stripEnv))
      return await KnowledgeCommands.history(
        k, sync: { _ = try await repos.sync(k.ctx.cfg.repos, maxAgeSec: k.ctx.cfg.repoMaxAgeSec) }, out: printOut, err: printErr)
    }
  },
  BotCommand(name: "digest", usage: "digest the knowledge channels once") { c in
    await withKnowledge(c) { k, _ in
      // slackio.ts over the Web API with the owner's user token (conversations.history/replies, users.info, permalinks).
      let reader: WebAPIChannelHistory
      do { reader = try await WebAPIChannelHistory.make(env: c.env) } catch {
        printErr("digest: \(jsMessage(error))")
        return 1
      }
      return await KnowledgeCommands.digest(k, reader: reader, out: printOut, err: printErr)
    }
  },
  BotCommand(name: "chat-decisions-dry", usage: "<transcript.jsonl> <session cwd> [lastTurns]: decisions one session would add") { c in
    await withKnowledge(c) { k, _ in await KnowledgeCommands.chatDecisionsDry(k, args: c.args, out: printOut, err: printErr) }
  },
  BotCommand(name: "chat-decisions-seed", usage: "queue past work sessions for chat decisions") { c in
    await withKnowledge(c) { k, _ in KnowledgeCommands.chatDecisionsSeed(k, out: printOut, err: printErr) }
  },
  BotCommand(name: "owner-backfill", usage: "[days]: learn from the owner's recent channel messages") { c in
    await withKnowledge(c) { k, _ in
      // The configured transport's reader (cli.ts: mcpfetch searchOwnerMessages, i.e. the connector by default).
      let reader: any SlackReader
      do { reader = try await assembly.transport(cfg: k.ctx.cfg, paths: c.paths, env: c.env, pack: k.ctx.pack).reader } catch {
        printErr("owner-backfill: \(jsMessage(error))")
        return 1
      }
      return await KnowledgeCommands.ownerBackfill(k, reader: reader, args: c.args, out: printOut, err: printErr)
    }
  },
  BotCommand(name: "session-memory", usage: "status | run | dry <transcript> <cwd> [--excerpt] | seed") { c in
    await withKnowledge(c) { k, secrets in await KnowledgeCommands.sessionMemory(k, args: c.args, secrets: secrets, out: printOut, err: printErr) }
  },
  // private/knowledge-hub: H's folder pass and D's document digest (their bodies live in KnowledgeCommands+Hub/+Docs).
  BotCommand(name: "hub", usage: KnowledgeCommands.hubUsageLine) { c in
    await withKnowledge(c) { k, secrets in await KnowledgeCommands.hub(k, args: c.args, secrets: secrets, out: printOut, err: printErr) }
  },
  BotCommand(name: "docs", usage: KnowledgeCommands.docsUsageLine) { c in
    await withKnowledge(c) { k, secrets in await KnowledgeCommands.docs(k, args: c.args, secrets: secrets, out: printOut, err: printErr) }
  },
]

private let printOut: KnowledgeCommands.Print = { print($0) }
private let printErr: KnowledgeCommands.Print = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }

/// Loads the config and builds the knowledge service for one CLI run; `body` gets it and the known secrets.
@BotActor
private func withKnowledge(_ c: CommandContext, _ body: @BotActor (BotKnowledge, [String]) async -> Int32) async -> Int32 {
  let cfg: Config
  do { cfg = try ConfigLoader.load(file: c.paths.configFile) } catch {
    printErr(jsMessage(error))
    return 1
  }
  // The pack's describe (texts, stripEnv, secretFileEnvs) and A's text engine, from the composition root.
  let pack = await assembly.packDescribe(c.paths)
  let k = assembly.knowledge(cfg: cfg, paths: c.paths, env: c.env, pack: pack)
  return await body(k, Egress.knownSecrets(env: c.env, secretFileEnvs: pack.secretFileEnvs, home: k.ctx.home))
}
