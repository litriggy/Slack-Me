import Foundation
import SlackMeKit

extension Render {
  /// site.ts: the shared review website (one claude.ai artifact, republished after every review). Server-rendered,
  /// self-contained HTML; every text from a PR or a model is escaped. Byte for byte as TS (vectors render-site).
  public enum Site {
    /// What renderSite reads besides its arguments: the principal's persona tokens `name` / `nameI`, the pack's texts
    /// (siteTitle, siteSearch) and the local time zone of its dates.
    public struct Context: Sendable {
      public var name: String
      public var nameI: String
      public var texts: [String: String]
      public var timeZone: TimeZone
      public init(name: String, nameI: String, texts: [String: String] = [:], timeZone: TimeZone) {
        self.name = name
        self.nameI = nameI
        self.texts = texts
        self.timeZone = timeZone
      }

      /// persona tokens(principal) → name / nameI.
      public init(principal: Config.Principal, texts: [String: String] = [:], timeZone: TimeZone) {
        let t = Persona.tokens(principal)
        self.init(
          name: t.first { $0.key == "name" }?.value ?? principal.name, nameI: t.first { $0.key == "nameI" }?.value ?? principal.name,
          texts: texts, timeZone: timeZone)
      }

      /// packText(key, fallback): the pack's wording when it has the key (even ""), else the fallback.
      func text(_ key: String, _ fallback: String) -> String { texts[key] ?? fallback }
    }

    static func sevLabel(_ s: Severity) -> String {
      switch s {
      case .blocking: "머지 전 필수"
      case .major: "고쳐야 함"
      case .minor: "작은 문제"
      }
    }

    struct Count {
      var blocking = 0, major = 0, minor = 0, raised = 0, dropped = 0, total = 0
      func of(_ s: Severity) -> Int {
        switch s {
        case .blocking: blocking
        case .major: major
        case .minor: minor
        }
      }
    }

    static func count(_ r: ReviewResult) -> Count {
      var c = Count()
      for f in r.findings {
        switch f.severity {
        case .blocking: c.blocking += 1
        case .major: c.major += 1
        case .minor: c.minor += 1
        }
      }
      c.raised = r.dropped.filter { $0.alreadyRaised == true }.count
      c.dropped = r.dropped.count - c.raised
      c.total = r.findings.count
      return c
    }

    static func verdict(_ r: ReviewResult) -> (text: String, kind: String) {
      let c = count(r)
      if c.total != 0 { return ("이슈 \(c.total)개", c.blocking != 0 ? "bad" : "warn") }
      if c.raised != 0 { return ("열린 지적 \(c.raised)개", "warn") }
      if !r.approveBlockers.isEmpty { return ("이슈 없음 · 승인 보류", "hold") }
      return ("이슈 없음", "ok")
    }

    /// `repo.split("/")[1] ?? repo`.
    static func repoName(_ repo: String) -> String {
      let parts = jsSplit(repo, "/")
      return parts.count > 1 ? parts[1] : repo
    }

    static func github(_ e: SiteEntry, _ ctx: Context) -> String {
      func link(_ t: String) -> String {
        guard let u = e.githubUrl, !u.isEmpty else { return t }
        return "<a href=\"\(esc(u))\">\(t)</a>"
      }
      switch e.status {
      case .posted: return link(e.result.findings.isEmpty ? "GitHub에서 승인함" : "GitHub에 코멘트함")
      case .awaitingApproval: return "GitHub 게시 대기 (\(esc(ctx.name)) 확인 전)"
      case .expired: return "GitHub 게시 안 함 (확인 만료)"
      default: return "GitHub 게시 안 함"
      }
    }

    /// `new Date(ms)` → local "YYYY-MM-DD".
    static func date(_ ms: Double, _ tz: TimeZone) -> String {
      guard ms.isFinite, abs(ms) <= 8.64e15 else { return "NaN-NaN-NaN" }
      let p = jsLocalParts(Int(ms.rounded(.towardZero)), timeZone: tz)
      return "\(p.year)-\(jsPadStart(String(p.month), 2, "0"))-\(jsPadStart(String(p.day), 2, "0"))"
    }

    /// The failure path as a chain of steps; the last one is the bad outcome.
    static func flow(_ f: ReviewFinding) -> String {
      let steps = Array((f.flowKo ?? []).map(jsTrim).filter { !$0.isEmpty }.prefix(6))
      if steps.count < 2 { return "" }
      let items = steps.enumerated().map { i, s in "<li class=\"st\(i == steps.count - 1 ? " bad" : "")\"><b>\(i + 1)</b>\(esc(s))</li>" }
        .joined(separator: "<li class=\"ar\" aria-hidden=\"true\"></li>")
      return "<figure class=\"flow\"><ol aria-label=\"\(esc("실패 흐름: " + steps.joined(separator: " → ")))\">\(items)</ol><figcaption>어떻게 문제가 되는지, 순서대로</figcaption></figure>"
    }

    static func findingCard(_ e: SiteEntry, _ f: ReviewFinding) -> String {
      let line = f.line.flatMap { $0 == 0 ? nil : $0 }
      let href = "https://github.com/\(e.repo)/blob/\(e.result.pr.headSha)/\(f.path)\(line.map { "#L\($0)" } ?? "")"
      let fix = f.fixKo.flatMap { $0.isEmpty ? nil : $0 }
      return """
        <article class="card \(f.severity.rawValue)">
        <header><span class="sev">\(sevLabel(f.severity))</span><h4>\(esc(f.titleKo))</h4></header>
        <a class="loc" href="\(esc(href))">\(esc(f.path))\(line.map { ":\($0)" } ?? "")</a>
        \(flow(f))
        <p>\(esc(f.whyKo))</p>
        \(fix.map { "<p class=\"fix\"><span>고치는 방법</span>\(esc($0))</p>" } ?? "")
        </article>
        """
    }

    static func tally(_ r: ReviewResult) -> String {
      let c = count(r)
      let sum = c.total + c.raised + c.dropped
      let all = sum == 0 ? 1 : sum
      func seg(_ n: Int, _ cls: String, _ label: String) -> String {
        n != 0 ? "<span class=\"seg \(cls)\" style=\"flex:\(n)\" title=\"\(esc(label)) \(n)개\"></span>" : ""
      }
      let label = "검토한 지적 \(all)개 중 남긴 이슈 \(c.total)개, 이미 달린 지적 \(c.raised)개, 걸러낸 지적 \(c.dropped)개"
      let raised = c.raised != 0 ? "<span><i class=\"raised\"></i>이미 달린 지적 \(c.raised)</span>" : ""
      return """
        <div class="tally" role="img" aria-label="\(esc(label))">
        <div class="bar">\(seg(c.total, "kept", "남긴 이슈"))\(seg(c.raised, "raised", "이미 달린 지적"))\(seg(c.dropped, "gone", "걸러낸 지적"))</div>
        <p class="legend"><span><i class="kept"></i>남긴 이슈 \(c.total)</span>\(raised)<span><i class="gone"></i>걸러낸 지적 \(c.dropped)</span></p>
        </div>
        """
    }

    static func section(_ e: SiteEntry, _ ctx: Context) -> String {
      let r = e.result
      let v = verdict(r)
      let blockers = r.findings.isEmpty && !r.approveBlockers.isEmpty ? "<p class=\"note\">승인하지 않은 이유: \(esc(r.approveBlockers.joined(separator: ", ")))</p>" : ""
      var fixed = ""
      if let res = r.resolved, !res.isEmpty {
        fixed = "<div class=\"fixed\"><h4>지난 리뷰에서 고쳐진 것 \(res.count)개</h4><ul>\(res.map { "<li><b>\(esc($0.titleKo))</b> \(esc($0.howKo))</li>" }.joined())</ul></div>"
      }
      var dropped = ""
      if !r.dropped.isEmpty {
        let items = r.dropped.map { d in "<li>\(d.alreadyRaised == true ? "<span class=\"tag\">이미 지적됨</span>" : "")<b>\(esc(d.titleKo))</b> \(esc(d.reasonKo))</li>" }
        dropped = "<details><summary>걸러낸 지적 \(r.dropped.count)개와 이유</summary><ul>\(items.joined())</ul></details>"
      }
      let cards = r.findings.isEmpty ? "" : "<div class=\"cards\">\(r.findings.map { findingCard(e, $0) }.joined(separator: "\n"))</div>"
      let meta =
        "\(esc(r.pr.title))<br>\(date(r.reviewedAt, ctx.timeZone)) · 작성자 \(esc(r.pr.author)) · +\(r.pr.additions)/−\(r.pr.deletions) · 커밋 \(esc(jsSlice(r.pr.headSha, 0, 7))) · <a href=\"\(esc(r.pr.url))\">PR 보기</a> · \(github(e, ctx))"
      return """
        <section class="band review" id="\(SiteAnchor.of(repo: e.repo, number: e.number))">
        <div class="wrap">
        <h2>\(esc(repoName(e.repo))) #\(e.number) <span class="v \(v.kind)">\(esc(v.text))</span></h2>
        <p class="meta">\(meta)</p>
        <p class="lead">\(esc(r.summaryKo))</p>
        \(blockers)
        \(fixed)
        \(tally(r))
        \(cards)
        \(dropped)
        </div>
        </section>
        """
    }

    static func boardRow(_ e: SiteEntry, _ max: Int) -> String {
      let c = count(e.result)
      let v = verdict(e.result)
      func w(_ n: Int) -> String { "\(toFixed(Swift.max(0, Double(n) / Double(max) * 100), 1))%" }
      let segs = [Severity.blocking, .major, .minor].map { s in
        c.of(s) != 0 ? "<span class=\"seg \(s.rawValue)\" style=\"width:\(w(c.of(s)))\" title=\"\(sevLabel(s)) \(c.of(s))개\"></span>" : ""
      }.joined()
      let label = "\(repoName(e.repo)) #\(e.number)"
      return
        "<li><a href=\"#\(SiteAnchor.of(repo: e.repo, number: e.number))\"><span class=\"name\">\(esc(label))</span><span class=\"track\">\(segs.isEmpty ? "<span class=\"clean\">이슈 없음</span>" : segs)</span><span class=\"v \(v.kind)\">\(esc(v.text))</span></a></li>"
    }

    /// site.ts renderSite(entries, updatedAt): newest review first.
    public static func render(_ entries: [SiteEntry], updatedAtMs: Double, context ctx: Context) -> String {
      let list = entries.jsSorted { a, b in b.result.reviewedAt - a.result.reviewedAt }
      let open = list.reduce(0) { $0 + $1.result.findings.count }
      let blocking = list.reduce(0) { $0 + count($1.result).blocking }
      let max = Swift.max(1, list.map(\.result.findings.count).max() ?? 1)
      let headline = list.isEmpty ? "아직 리뷰가 없어요" : "리뷰 \(list.count)건 · 남은 이슈 \(open)개\(blocking != 0 ? " (머지 전 필수 \(blocking)개)" : "")"
      let title = esc(ctx.text("siteTitle", "PR 리뷰"))
      var board = ""
      if !list.isEmpty {
        board =
          "<ol class=\"board\">\(list.map { boardRow($0, max) }.joined())</ol>\n<p class=\"key\"><span><i style=\"background:var(--coral)\"></i>머지 전 필수</span><span><i style=\"background:#f5a56f\"></i>고쳐야 함</span><span><i style=\"background:#b9c9c2\"></i>작은 문제</span><span>막대 길이 = 이슈 수</span></p>"
      }
      return """
        <!DOCTYPE html>
        <html lang="ko">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(title)</title>
        <meta name="claude:search" content="\(esc(ctx.text("siteSearch", Static.siteSearch)))">
        <link rel="preconnect" href="https://fonts.googleapis.com">
        <link href="https://fonts.googleapis.com/css2?family=Inter+Tight:wght@600;700&family=Inter:wght@400;600&display=swap" rel="stylesheet">
        <style>
        \(Static.siteCSS)
        </style>
        </head>
        <body>
        <header class="band top">
        <div class="wrap">
        <h1>\(title)</h1>
        <p class="sum">\(esc(headline))</p>
        \(board)
        </div>
        </header>
        <main>
        \(list.map { section($0, ctx) }.joined(separator: "\n"))
        </main>
        <footer class="band"><div class="wrap">PR 요청을 받으면 자동으로 리뷰해서 실제로 문제가 될 지적만 남겨요. GitHub 리뷰는 \(esc(ctx.nameI)) 확인한 뒤에만 올라가요. 마지막 갱신 \(date(updatedAtMs, ctx.timeZone))</div></footer>
        <script>{const go=()=>{const id=decodeURIComponent(location.hash.slice(1));const el=id&&document.getElementById(id);if(el)el.scrollIntoView({block:"start"})};addEventListener("hashchange",go);go();}</script>
        </body>
        </html>

        """
    }
  }
}
