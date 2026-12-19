// Agents D and L (private/knowledge-hub/PLAN.md §3.2, §9): `slackme-bot docs status | list | fetch <url>` — the
// imported-document digest. Counts, ids, kinds, projects, statuses, titles and a link's host only: never a document's
// text, its summary or a whole link. `fetch` is the deploy check of a link import: one real connector run for the link,
// printing only the source kind, the page's title, its length and whether it was cut (nothing is written).
import SlackMeKit

extension KnowledgeCommands {
  /// The usage line (D's tests pin it; `fetch` prints its own).
  public static let docsUsageLine = "status | list"
  public static let docsFetchUsage = "사용법: docs fetch <https://… Notion 또는 Confluence 링크>"

  public static func docs(_ k: BotKnowledge, args: [String], secrets: [String], out: Print, err: Print) async -> Int32 {
    let d = k.docs
    switch args.first {
    case "status":
      out(d.status())
      return 0
    case "list":
      let lines = d.listLines()
      if lines.isEmpty { out("넣은 자료가 없어요") }
      for l in lines { out(l) }
      return 0
    case "fetch":
      guard args.count == 2 else {
        err(docsFetchUsage)
        return 1
      }
      let target: DocLink.Target
      switch DocLink.check(args[1]) {
      case let .refuse(why):
        err(why)
        return 1
      case let .ok(t): target = t
      }
      do {
        let p = try await d.links.fetch(target)
        // The title only when it passes the egress check (it is page data).
        let title = p.title.map { d.problem($0, secrets: secrets) == nil ? $0 : "(표시 안 함)" } ?? "-"
        out("source=\(p.source.rawValue) · title=\(title) · chars=\(jsLength(p.text)) · truncated=\(p.truncated)")
        return 0
      } catch let f as LinkFetch.Failure {
        err(f.reason)
        return 1
      } catch {
        err("claude를 실행하지 못했어요: \(jsSlice(jsMessage(error), 0, 200))")
        return 1
      }
    default:
      err("사용법: docs \(docsUsageLine)")
      return 1
    }
  }
}
