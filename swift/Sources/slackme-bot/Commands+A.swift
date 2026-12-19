// Agent A's subcommands: doctor (model CLI detection → state/backends.json) and tours (cli.ts `tours`: a local
// review page for the latest review of every PR, never published).
import Foundation
import SlackMeCore
import SlackMeKit
import SlackMeKnowledge
import SlackMeLLM

let commandsA: [BotCommand] = [
  BotCommand(name: "doctor", usage: "detect the model CLIs and their login state (→ state/backends.json)") { ctx in
    await CommandsA.doctor(ctx)
  },
  BotCommand(name: "tours", usage: "write a local tour page for the latest review of every PR [out dir]") { ctx in
    await CommandsA.tours(ctx)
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

  /// cli.ts `tours [out dir]`: one file per PR, its path on stdout; a failure goes to stderr and the rest go on.
  static func tours(_ ctx: CommandContext) async -> Int32 {
    guard let cfg = config(ctx) else { return 1 }  // cli.ts loads the config before any command
    let store = JsonStore("reviews.json", dir: ctx.paths.stateDir) { ["jobs": []] }
    let jobs = (store.read()["jobs"]?.arrayValue ?? []).map(ReviewJob.init(json:))
    // The pack's describe: stripEnv for the git/gh env (its texts are only the site's).
    let pack = await assembly.packDescribe(ctx.paths)
    let pages = Render.Pages(paths: ctx.paths, config: cfg, env: ctx.env, pack: pack)
    for j in Render.Tour.latestPerPR(jobs) {
      guard let result = j.result else { continue }
      do {
        print(try await pages.writeTour(job: j, result: result, dir: ctx.args.first, base: nil, clone: nil))
      } catch {
        stderr("\(j.repo)#\(j.number): \(jsSlice(jsMessage(error), 0, 200))")
      }
    }
    return 0
  }
}
