// `slackme-bot [command] [args…] [--data-root <dir>]` (owner: agent C). Dispatches through BotCommands.all; no command =
// `run`. Each wave-1 agent registers its own commands in its Commands+<letter>.swift file only.
// run, ask, probe and canary start only with an explicitly named data root (LaunchArgs: never the code root by accident).
import Foundation
import SlackMeCore
import SlackMeKit

let launch: LaunchArgs.Parsed
do {
  launch = try LaunchArgs.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
  FileHandle.standardError.write(Data("slackme-bot: \(error)\n".utf8))
  exit(2)
}
// Decided from the process environment as it was given, before the option is copied into it.
let processEnv = ProcessInfo.processInfo.environment
if let root = launch.dataRoot { setenv("SLACKME_DATA_ROOT", LaunchArgs.absolute(root), 1) }
let paths = Paths.resolve()
let env = BotEnv.load(paths: paths)
let name = launch.command

if name == "help" || name == "--help" || name == "-h" {
  print("usage: slackme-bot <command> [args…] [--data-root <dir>]")
  for c in BotCommands.all { print("  \(c.name)  \(c.usage)") }
  exit(0)
}
guard let command = BotCommands.all.first(where: { $0.name == name }) else {
  FileHandle.standardError.write(Data("slackme-bot: unknown command \(name) (try help)\n".utf8))
  exit(2)
}
if let why = LaunchArgs.refusal(launch, processEnv: processEnv, codeRoot: paths.codeRoot) {
  FileHandle.standardError.write(Data((why + "\n").utf8))
  exit(2)
}
let code = await command.run(CommandContext(paths: paths, env: env, args: launch.args))
exit(code)
