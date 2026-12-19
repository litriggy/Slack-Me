// `slackme-bot tool inspect|probe|install|remove|list` (SlackMePack ToolCommand): tool packages for 설정 › 도구.
// Exactly one JSON line on stdout; the bot log and a server's stderr go to stderr; exit 2 on a usage error (nothing on
// stdout), else 0. Every subcommand but inspect needs the data root named: --data-root (main.swift puts it into
// SLACKME_DATA_ROOT) or SLACKME_DATA_ROOT, never the code root by default.
import Darwin
import Foundation
import SlackMeKit
import SlackMePack

let commandsT: [BotCommand] = [
  BotCommand(name: "tool", usage: ToolCommand.usageLine) { ctx in await runTool(ctx) }
]

private func runTool(_ ctx: CommandContext) async -> Int32 {
  let err: @Sendable (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
  Log.redirect(to: err)  // stdout carries only the JSON line
  let options: ToolCommand.Options
  do {
    options = try ToolCommand.parse(ctx.args)
  } catch {
    err(error.message)
    return 2
  }
  if options.needsDataRoot && (getenv("SLACKME_DATA_ROOT").map { String(cString: $0) } ?? "").isEmpty {
    err(ToolCommand.dataRootText)
    return 2
  }
  let tool = ToolContext(paths: ctx.paths, env: ctx.env, home: assembly.ownerHome(ctx.env), log: { Log.write("tool", $0) })
  let line = await ToolCommand.run(options, tool)
  FileHandle.standardOutput.write(Data((JSONWriter.stringify(line) + "\n").utf8))
  return 0
}
