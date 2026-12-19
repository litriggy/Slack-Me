// `slackme-save`: the app-save protocol (scripts/app-save.ts in Swift; SlackMeKit/Save). The app runs it with the bot's
// environment (SLACKME_DATA_ROOT, SLACKME_CODE_ROOT) and ONE JSON request on stdin; it prints ONE JSON line and exits 0.
// With mcpServers in the config (or a config/wording.json), LocalPack's parts join the save natively: mcpServers is
// risky (실행) and the files its secretEnv names hold are known secrets. No server is started.
import Darwin
import Foundation
import SlackMeKit
import SlackMePack

let input = Array(FileHandle.standardInput.readDataToEndOfFile())
let base = ProcessInfo.processInfo.environment
let paths = Paths.resolve(env: base)
let env = BotEnv.load(paths: paths, base: base)
let home = base["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()  // os.homedir()

/// This executable's real path: slackme-guard sits beside it (Contents/MacOS, or swift/.build/<cfg>).
func ownPath() -> String {
  let p = JSPath.resolve([Bundle.main.executablePath ?? CommandLine.arguments[0]], cwd: JSPath.currentDirectory())
  guard let r = realpath(p, nil) else { return p }
  defer { free(r) }
  return String(cString: r)
}

let pack = LocalPackSaveSource.forInstall(paths: paths, home: home, env: env)
let ctx = Save.Context(paths: paths, env: env, home: home, pack: pack, guardBinary: HookCommand.binary(besides: ownPath()))
let line = await Save.handle(input, ctx)
FileHandle.standardOutput.write(Data((line + "\n").utf8))
exit(0)
