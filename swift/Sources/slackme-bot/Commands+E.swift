// Agent E's subcommands (reviews): cli.ts review-dry, site-build, site-publish. Each run gets A's ReviewEngine,
// ReviewPages and TextEngine and F's pack describe from the composition root (BotAssembly).
import SlackMeCore
import SlackMeKit
import SlackMeReview

let commandsE: [BotCommand] = [
  BotCommand(name: "review-dry", usage: "review-dry <owner/repo> <number> [--saved] [--doc] [--pending-test]") { c in
    await ReviewCLI.reviewDry(c, parts: await reviewParts(c))
  },
  BotCommand(name: "site-build", usage: "render the review site into review/site/index.html (publishes nothing)") { c in
    await ReviewCLI.siteBuild(c, parts: await reviewParts(c))
  },
  BotCommand(name: "site-publish", usage: "render and publish the review site (config review.site)") { c in
    await ReviewCLI.sitePublish(c, parts: await reviewParts(c))
  },
]

/// The parts for one run; an unreadable config leaves them empty (the command reports the config error itself).
private func reviewParts(_ c: CommandContext) async -> ReviewCommandParts {
  guard let cfg = try? ConfigLoader.load(file: c.paths.configFile) else { return ReviewCommandParts() }
  let pack = await assembly.packDescribe(c.paths)
  return assembly.reviewCommandParts(cfg: cfg, paths: c.paths, env: c.env, pack: pack)
}
