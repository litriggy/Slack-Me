import Foundation
import SlackMeKit

extension Render.Tour {
  static func severityWord(_ s: Severity) -> String {
    switch s {
    case .blocking: "중요"
    case .major: "보통"
    case .minor: "사소"
    }
  }

  static let lang: [String: String] = [
    "rs": "rust", "ts": "typescript", "tsx": "typescript", "js": "javascript", "mjs": "javascript", "go": "go", "json": "json", "yml": "yaml",
    "yaml": "yaml", "toml": "ini", "md": "markdown", "sh": "bash", "sql": "sql", "py": "python", "sol": "plaintext",
  ]

  /// `LANG[(p ?? "").split(".").pop() ?? ""] ?? "plaintext"`.
  static func langOf(_ p: String?) -> String { lang[jsSplit(p ?? "", ".").last ?? ""] ?? "plaintext" }

  static let githubURL = JSRegex(#"^https:\/\/github\.com\/"#)

  /// Only GitHub, only as a link.
  static func ghLink(_ u: String, _ label: String) -> String {
    githubURL.test(u) ? "<a href=\"\(Render.esc(u))\">\(Render.esc(label))</a>" : ""
  }

  static func codeTable(_ rows: [Row], _ lang: String) -> String {
    func line(_ r: Row) -> String {
      if r.kind == .hunk { return "<tr class=\"hunk\"><td colspan=\"4\">\(Render.esc(r.text))</td></tr>" }
      let mark = r.kind == .add ? "+" : r.kind == .del ? "-" : ""
      return
        "<tr class=\"\(r.kind.rawValue)\(r.hit ? " hit" : "")\"><td class=\"ln\">\(Render.num(r.old))</td><td class=\"ln\">\(Render.num(r.new))</td><td class=\"mk\">\(mark)</td><td><code class=\"language-\(lang)\">\(Render.esc(r.text))</code></td></tr>"
    }
    func side(_ keep: RowKind) -> String {
      "<table class=\"code\">\(rows.filter { $0.kind == .hunk || $0.kind == .ctx || $0.kind == keep }.map(line).joined())</table>"
    }
    return "<div class=\"unified\"><table class=\"code\">\(rows.map(line).joined())</table></div><div class=\"split\"><div>\(side(.del))</div><div>\(side(.add))</div></div>"
  }

  static func stepHtml(_ s: Step, _ i: Int) -> String {
    let esc = Render.esc as (String) -> String
    let inline = Render.inline
    let chip = s.severity.map { "<span class=\"chip \($0.rawValue)\">\(severityWord($0))</span>" } ?? ""
    var whereHtml = ""
    if let p = s.path, !p.isEmpty {
      let line = s.line.flatMap { $0 == 0 ? nil : ":\($0)" } ?? ""
      whereHtml = "<p class=\"where\"><code>\(esc(p))\(line)</code>\(s.outside == true ? " <span class=\"chip outside\">변경 밖</span>" : "")</p>"
    }
    let text = s.text.map { "<p>\(inline($0))</p>" }.joined()
    func table(_ fs: [FileStat]) -> String {
      "<table class=\"files\">\(fs.map { "<tr><td><code>\(esc($0.path))</code></td><td class=\"add\">+\(Render.num($0.add))</td><td class=\"del\">-\(Render.num($0.del))</td></tr>" }.joined())</table>"
    }
    var diagrams = ""
    if let ds = s.diagrams, !ds.isEmpty {
      let items = ds.map { d in
        let flow = d.flow.isEmpty ? "" : "<span class=\"flow\">\(d.flow.map { "<span class=\"box\">\(inline($0))</span>" }.joined(separator: "<span class=\"arrow\">→</span>"))</span>"
        let place = d.place.isEmpty ? "" : "<span class=\"dwhere\"><code>\(esc(d.place))</code></span>"
        return
          "<button type=\"button\" class=\"diagram \(d.severity.rawValue)\" data-goto=\"\(d.step)\"><span class=\"dhead\"><span class=\"chip \(d.severity.rawValue)\">\(severityWord(d.severity))</span> \(inline(d.title))</span>\(flow)\(place)</button>"
      }
      diagrams = "<h3>도해</h3><div class=\"diagrams\">\(items.joined())</div>"
    }
    let testsLine = (s.tests ?? 0) != 0 ? "<p class=\"muted\">테스트 파일 \(s.tests!)개도 바뀌었어요</p>" : ""
    var methods = testsLine
    if let ms = s.methods, !ms.isEmpty {
      let files = ms.map { m in
        let chips = m.items.map { it in
          if let step = it.step {
            return "<button type=\"button\" class=\"mchip hit \(it.severity?.rawValue ?? "undefined")\" data-goto=\"\(step)\" title=\"지적 보기\">\(esc(it.name))</button>"
          }
          return "<span class=\"mchip\(it.removed ? " gone" : "")\"\(it.removed ? " title=\"삭제됨\"" : "")>\(esc(it.name))</span>"
        }.joined()
        let more = m.more != 0 ? "<span class=\"muted\">외 \(m.more)개</span>" : ""
        return
          "<div class=\"mfile\"><div class=\"mpath\"><code>\(esc(m.path))</code> <span class=\"add\">+\(Render.num(m.add))</span> <span class=\"del\">-\(Render.num(m.del))</span></div><div class=\"mchips\">\(chips)\(more)</div></div>"
      }
      let moreFiles = (s.methodsMore ?? 0) != 0 ? "<p class=\"muted\">파일 \(s.methodsMore!)개 더</p>" : ""
      methods = "<h3>바뀐 메소드</h3><div class=\"methods\">\(files.joined())\(moreFiles)\(testsLine)</div>"
    }
    var dirs = ""
    if let ds = s.dirs, !ds.isEmpty {
      let rows = ds.map { d in
        "<tr><td><code>\(esc(d.dir))</code></td><td class=\"muted\">파일 \(d.files)개</td><td class=\"add\">+\(Render.num(d.add))</td><td class=\"del\">-\(Render.num(d.del))</td><td>\(d.gone ? "<span class=\"chip\">삭제</span>" : "")</td></tr>"
      }
      dirs = "<h3>바뀐 곳</h3><table class=\"dirs\">\(rows.joined())</table>"
    }
    // The overview folds the plain file table under its diagrams and methods.
    var files = ""
    if let fs = s.files, !fs.isEmpty {
      if s.kind == .overview {
        let open = diagrams.isEmpty && methods.isEmpty && dirs.isEmpty ? " open" : ""
        files = "\(diagrams)\(dirs)\(methods)<details class=\"allfiles\"\(open)><summary>파일 \(fs.count)개 모두 보기</summary>\(table(fs))</details>"
      } else {
        files = table(fs)
      }
    }
    var dropped = ""
    if let ds = s.dropped {
      let items = ds.map { d in
        "<li>\(d.raised ? "<span class=\"chip\">이미 달린 지적</span> " : "")\(inline(d.title)) <span class=\"muted\">\(inline(d.reason))</span></li>"
      }
      dropped = "<details><summary>펼치기</summary><ul>\(items.joined())</ul></details>"
    }
    let code = s.rows.isEmpty ? "" : codeTable(s.rows, langOf(s.path))
    return "<section class=\"step\" data-step=\"\(i)\" id=\"step-\(i)\"><h2>\(chip)\(inline(s.title))</h2>\(whereHtml)<div class=\"note\">\(text)</div>\(files)\(dropped)\(code)</section>"
  }

  /// `new Date(ms + 9h).toISOString().slice(0, 16).replace("T", " ")`; toISOString's RangeError when out of range.
  static func kst(_ ms: Double) throws -> String {
    guard let iso = jsISOString((ms + 9 * 3_600_000).rounded(.towardZero)) else { throw BotError("Invalid time value", name: "RangeError") }
    return jsReplaceFirst(jsSlice(iso, 0, 16), "T", " ")
  }

  static let scriptClose = JSRegex(#"<\/script"#, "gi")

  /// review-tour.ts renderTour(t, assets): the page, with highlight.js (`hljs`, `license`) inlined.
  public static func render(_ t: Model, hljs: String, license: String) throws -> String {
    let nav = t.steps.enumerated().map { i, s in
      let chip = s.severity.map { "<span class=\"chip \($0.rawValue)\">\(severityWord($0))</span> " } ?? ""
      return "<li><button type=\"button\" data-step=\"\(i)\"><span class=\"n\">\(i)</span><span>\(chip)\(Render.inline(s.title))</span></button></li>"
    }.joined()
    func script(_ s: String) -> String { scriptClose.replace(s) { _ in "<\\/script" } }
    let name = jsSplit(t.repo, "/").last ?? ""
    let steps = t.steps.enumerated().map { i, s in stepHtml(s, i) }.joined(separator: "\n")
    return """
      <!doctype html>
      <html lang="ko"><head><meta charset="utf-8">
      <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'">
      <meta name="referrer" content="no-referrer"><meta name="viewport" content="width=device-width">
      <title>\(Render.esc("\(name) #\(t.number) 리뷰"))</title><style>\(Render.Static.tourCSS)</style></head>
      <body><header><h1>\(Render.esc(name)) #\(t.number) \(Render.esc(t.title))</h1>
      <span class="meta">head <code>\(Render.esc(jsSlice(t.head, 0, 7)))</code> · base <code>\(Render.esc(jsSlice(t.base, 0, 7)))</code> · 리뷰 \(try kst(t.reviewedAt)) KST · \(Render.esc(t.verdict))</span>
      <span class="meta">\(ghLink(t.url, "GitHub에서 열기"))</span></header>
      <div class="tour"><nav><ol style="list-style:none;margin:0;padding:0">\(nav)</ol></nav>
      <main><div class="tools"><button type="button" id="prev">이전</button><button type="button" id="next">다음</button><span class="muted" id="pos"></span><button type="button" id="split">나란히 보기</button><span class="muted">← → 키로 이동</span></div>
      \(steps)</main></div>
      <script>/* highlight.js 11.12.0 — BSD-3-Clause
      \(script(license))*/
      \(script(hljs))</script>
      <script>\(script(Render.Static.tourUI))</script></body></html>

      """
  }
}
