// `slackme-bot onboard status|discover|login|channel` (SlackMeCore Onboard): the first-time setup, before any config exists.
// Exactly one JSON line on stdout; the bot log and progress go to stderr; exit 2 on a usage error, else 0. A SIGTERM or
// SIGINT during `login` (the app's cancel) stops claude, and the run still prints its one line (the cancel).
import Dispatch
import Foundation
import SlackMeCore
import SlackMeKit

let commandsO: [BotCommand] = [
  BotCommand(name: "onboard", usage: Onboard.usageLine) { ctx in await runOnboard(ctx) }
]

private func runOnboard(_ ctx: CommandContext) async -> Int32 {
  let err: @Sendable (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
  Log.redirect(to: err)  // stdout carries only the JSON line
  let options: Onboard.Options
  do {
    options = try Onboard.parse(ctx.args)
  } catch {
    err(error.message)
    return 2
  }
  let pack = await assembly.packDescribe(ctx.paths)
  let cfg = try? ConfigLoader.load(file: ctx.paths.configFile)
  var onboard = OnboardContext(
    paths: ctx.paths, env: ctx.env, home: assembly.ownerHome(ctx.env), stripEnv: pack.stripEnv, guardBinary: assembly.guardBinary,
    claudeConfigured: [cfg?.backends.bins.claude].compactMap { $0 }, progress: err)
  onboard.session = assembly.session
  let cancel = options.sub == .login ? stopChildrenOnSignal() : []
  let line = await Onboard.run(options, onboard)
  withExtendedLifetime(cancel) {}
  FileHandle.standardOutput.write(Data((JSONWriter.stringify(line) + "\n").utf8))
  return 0
}

/// SIGTERM/SIGINT stop the children (claude), SIGKILL 3 s later; the process itself goes on to print its line.
private func stopChildrenOnSignal() -> [any DispatchSourceSignal] {
  [SIGTERM, SIGINT].map { sig in
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
    // @Sendable: Dispatch runs it on a global queue (see ShutdownSignals).
    src.setEventHandler { @Sendable in
      ChildRegistry.shared.terminateAll()
      DispatchQueue.global().asyncAfter(deadline: .now() + 3) { ChildRegistry.shared.terminateAll(SIGKILL) }
    }
    src.resume()
    return src
  }
}
