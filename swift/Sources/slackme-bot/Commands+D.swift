// Agent D's subcommands (knowledge). The bodies live in SlackMeKnowledge/KnowledgeCommands.swift; this file only builds
// the collaborators, from the composition root (BotAssembly: the pack's describe, A's text engine, B's readers).
import Foundation
import SlackMeCore
import SlackMeKit
import SlackMeKnowledge

let commandsD: [BotCommand] = [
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
  BotCommand(name: "session-memory", usage: "status | dry <transcript> <cwd> [--excerpt] | seed") { c in
    await withKnowledge(c) { k, secrets in await KnowledgeCommands.sessionMemory(k, args: c.args, secrets: secrets, out: printOut, err: printErr) }
  },
  // private/knowledge-hub: H's folder pass and D's document digest (their bodies live in KnowledgeCommands+Hub/+Docs).
  BotCommand(name: "hub", usage: KnowledgeCommands.hubUsageLine) { c in
    await withKnowledge(c) { k, _ in KnowledgeCommands.hub(k, args: c.args, out: printOut, err: printErr) }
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
