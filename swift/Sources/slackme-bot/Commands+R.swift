// `slackme-bot mcp rex --data-root <D> [--state-dir <S>] [--read-only]` (SlackMePack RexServer): the built-in Rex MCP
// server on stdio, which LocalPack names as the `rex` server when the config has rex hosts. stdout carries only JSON-RPC
// (the bot log goes to stderr); it ends when stdin closes. A usage error exits 2 with nothing on stdout.
import Foundation
import SlackMeKit
import SlackMePack

let commandsR: [BotCommand] = [
  BotCommand(name: "mcp", usage: RexServer.usage) { ctx in await runMCP(ctx) }
]

private func runMCP(_ ctx: CommandContext) async -> Int32 {
  let err: @Sendable (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
  Log.redirect(to: err)
  let options: RexServer.Options
  do {
    options = try RexServer.parse(ctx.args)
  } catch {
    err(error.message)
    return 2
  }
  let server = RexServer(paths: ctx.paths, env: ctx.env, processEnv: ProcessInfo.processInfo.environment, options: options)
  await server.serve(RexServer.stdinLines()) { line in FileHandle.standardOutput.write(Data((line + "\n").utf8)) }
  return 0
}
