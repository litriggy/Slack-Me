// Agents D and L (private/knowledge-hub/PLAN.md §3.2, §9): `slackme-bot docs status | run | list | fetch <url>` — the
// imported-document digest. Counts, ids, kinds, projects, statuses, titles and a link's host only: never a document's
// text, its summary or a whole link. `fetch` is the deploy check of a link import: one real connector run for the link,
// printing only the source kind, the page's title, its length and whether it was cut (nothing is written).
import SlackMeKit

extension KnowledgeCommands {
  /// The usage line (D's tests pin it; `fetch` prints its own).
  public static let docsUsageLine = "status | run | list"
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
    case "run":
      let r = await d.run(secrets: secrets, force: true)
      switch r.outcome {
      case .disabled: err("지식 폴더가 꺼져 있어요 (config hub.enabled)")
      case .location: err("지식 폴더 위치를 쓸 수 없어요: \(r.location ?? "-")")
      case .busy: err("다른 회차가 실행 중이에요")
      case .idle: out("요약할 자료가 없어요")
      case .ran:
        out(
          "자료 \(r.taken)개: 완료 \(r.done) · 업무 자료 아님 \(r.rejected) · 실패 \(r.failed) (모델 실행 \(r.runs)회)"
            + (r.fetched == 0 ? "" : " · 링크 \(r.fetched)개 가져옴")
            + (r.problems.isEmpty ? "" : " · 문제 \(r.problems.count)건 (\(r.problems[0]))"))
      }
      return (r.outcome == .ran && r.problems.isEmpty) || r.outcome == .idle ? 0 : 1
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
