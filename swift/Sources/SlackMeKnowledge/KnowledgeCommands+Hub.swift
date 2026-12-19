// `slackme-bot hub status`: the knowledge folder's settings, location verdict and last pass (counts, categories,
// paths; never content). The loop runs the passes.
import SlackMeKit

extension KnowledgeCommands {
  public static let hubUsageLine = "status"
  public static let hubUsage = "사용법: hub \(hubUsageLine)"

  public static func hub(_ k: BotKnowledge, args: [String], out: Print, err: Print) -> Int32 {
    hub(k.hub, args: args, out: out, err: err)
  }

  /// The same on a given folder pass (tests inject one whose location check accepts their temp dirs).
  public static func hub(_ h: KnowledgeHub, args: [String], out: Print, err: Print) -> Int32 {
    switch args.first {
    case "status":
      out(h.status())
      return 0
    default:
      err(hubUsage)
      return 1
    }
  }
}
