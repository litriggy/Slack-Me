// Agent A's subcommand: doctor (model CLI detection → state/backends.json).
import Foundation
import SlackMeCore
import SlackMeKit
import SlackMeLLM

let commandsA: [BotCommand] = [
  BotCommand(name: "doctor", usage: "detect the model CLIs and their login state (→ state/backends.json)") { ctx in
    await CommandsA.doctor(ctx)
  },
]

enum CommandsA {
  static func stderr(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

  static func config(_ ctx: CommandContext) -> Config? {
    do {
      return try ConfigLoader.load(file: ctx.paths.configFile)
    } catch {
      stderr(jsMessage(error))
      return nil
    }
  }

  /// claude (main), agy (review stage A), codex (detection only): path, version, login → state/backends.json.
  static func doctor(_ ctx: CommandContext) async -> Int32 {
    guard let cfg = config(ctx) else { return 1 }
    // The checks run with the connector env: minus the pack's stripEnv fragments too.
    let strip = (await assembly.packDescribe(ctx.paths)).stripEnv
    do {
      let rows = try await Detect.doctor(config: cfg, paths: ctx.paths, env: ctx.env, home: NSHomeDirectory(), stripEnv: strip)
      for r in rows { print(Detect.summary(r, config: cfg, env: ctx.env)) }
      print("→ \(ctx.paths.state("backends.json"))")
      return 0
    } catch {
      stderr("doctor: \(jsMessage(error))")
      return 1
    }
  }
}
