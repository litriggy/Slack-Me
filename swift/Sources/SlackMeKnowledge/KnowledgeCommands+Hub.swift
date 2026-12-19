// Agent H (private/knowledge-hub/PLAN.md): `slackme-bot hub status | run` — the knowledge folder's settings, location
// verdict and last pass (counts, categories, paths; never content), and one pass now.
import SlackMeKit

extension KnowledgeCommands {
  public static let hubUsageLine = "status | run"
  public static let hubUsage = "사용법: hub \(hubUsageLine)"

  public static func hub(_ k: BotKnowledge, args: [String], secrets: [String], out: Print, err: Print) async -> Int32 {
    await hub(k.hub, args: args, secrets: secrets, out: out, err: err)
  }

  /// The same on a given folder pass (tests inject one whose location check accepts their temp dirs).
  public static func hub(_ h: KnowledgeHub, args: [String], secrets: [String], out: Print, err: Print) async -> Int32 {
    switch args.first {
    case "status":
      out(h.status())
      return 0
    case "run":
      let r = await h.run(secrets: secrets, force: true)
      switch r.outcome {
      case .disabled:
        err("지식 폴더가 꺼져 있어요 (config hub.enabled)")
        return 1
      case .busy:
        err("다른 회차가 실행 중이에요")
        return 1
      case .refused:
        err("폴더 위치를 쓸 수 없어요: \(r.location ?? "")")
        return 1
      case .notDue, .ran:
        var line = "프로젝트 \(r.projects.count)개 · 파일 \(r.written.count)개 갱신 · \(r.removed.count)개 정리"
        line += " · 답변용 사본 \(r.answerWritten.count)개 갱신 · \(r.answerRemoved.count)개 정리"
        if !r.skipped.isEmpty { line += " · 건너뜀 " + r.skipped.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ") }
        out(line)
        for w in r.warnings { out("경고: \(w)") }
        return 0
      }
    default:
      err(hubUsage)
      return 1
    }
  }
}
