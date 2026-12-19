// private/knowledge-hub (agent L, PLAN §9, §10): the save tool's doc-import-link op, the link rules (DocLink.check) and
// NFC at import (doc-import too). Scratch data roots, a fixture HOME and FAKE links only; nothing is fetched here.
import Foundation
import SlackMePack
import SlackMeTesting
import Testing

private let linkToken = "gh" + "p_" + "FAKE" + String(repeating: "0", count: 32)
private let linkKnownSecret = "fake-api-key-value-FAKE-000111"
private let notionURL = "https://www.notion.so/fake-team/FAKE-design-0123456789abcdef0123456789abcdef"

/// The fixture data root with one work project (~/work/example-repo under a fixture HOME) in its config.
private struct LinkSaveWorld {
  let data: TempDataRoot
  let home: String
  let clock = FakeClock(1_781_587_500_000)  // 2026-06-16T05:25:00Z
  let label = "work-example-repo"

  init() throws {
    data = try TempDataRoot()
    home = JSPath.join(data.base, "home")
    try FS.mkdirp(JSPath.join(home, "work", "example-repo"))
    var cfg = try JSONParser.parse(try FS.readText(data.paths.configFile)).objectValue!
    var k = cfg["knowledge"]?.objectValue ?? [:]
    k["chatDecisions"] = ["projects": ["~/work/example-repo"]]
    cfg["knowledge"] = .object(k)
    try FS.writeFile(data.paths.configFile, JSONWriter.stringify(.object(cfg), indent: 2) + "\n")
  }

  var inbox: String { JSPath.join(data.paths.stateDir, "docs") }
  func docDir(_ id: String) -> String { JSPath.join(inbox, id) }
  func mode(_ p: String) -> String { String(try! FS.stat(p).mode & 0o777, radix: 8) }

  func save(_ op: JSONValue, env: [String: String] = [:]) async -> (JSObject, String) {
    let ctx = Save.Context(paths: data.paths, env: data.env(env), home: home, clock: clock, guardBinary: "/nonexistent/slackme-guard")
    let line = await Save.handle(Array(JSONWriter.stringify(op).utf8), ctx)
    return ((try? JSONParser.parse(line))?.objectValue ?? JSObject(), line)
  }

  func linkOp(_ fields: JSObject = [:]) -> JSONValue {
    var o: JSObject = ["kind": "doc-import-link", "url": .string(notionURL), "docKind": "design", "project": .string(label), "date": "2026-06-15"]
    for (k, v) in fields { o[k] = v }
    return .object(o)
  }

  func meta(_ id: String) throws -> DocMeta { DocMeta(json: try JSONParser.parse(try FS.readText(JSPath.join(docDir(id), "meta.json")))) }
  func remove() { data.remove() }
}

@Suite("doc links: the rules (DocLink.check)")
struct DocLinkRuleTests {
  @Test("Notion and Confluence pass, normalised: lower-case host, :443 dropped, non-ASCII percent-encoded")
  func accepted() {
    func ok(_ url: String) -> DocLink.Target? { if case let .ok(t) = DocLink.check(url) { t } else { nil } }
    #expect(ok("  \(notionURL)\n") == DocLink.Target(url: notionURL, host: "www.notion.so", source: .notion))
    #expect(ok("HTTPS://WWW.Notion.SO:443/FAKE-Page-abc?pvs=4") == DocLink.Target(url: "https://www.notion.so/FAKE-Page-abc?pvs=4", host: "www.notion.so", source: .notion))
    #expect(ok("https://notion.so/FAKE")?.source == .notion && ok("https://fake-team.notion.site/FAKE-0123")?.source == .notion)
    #expect(ok("https://fake-team.atlassian.net/wiki/spaces/FAKE/pages/1")?.source == .confluence && ok("https://fake-team.atlassian.net/wiki")?.source == .confluence)
    #expect(ok("https://fake-team.atlassian.net/wiki/spaces/FAKE/pages/1/설계 문서".replacingOccurrences(of: " ", with: "+"))?.url
      == "https://fake-team.atlassian.net/wiki/spaces/FAKE/pages/1/%EC%84%A4%EA%B3%84+%EB%AC%B8%EC%84%9C")
    #expect(ok("https://www.notion.so/FAKE#heading-1")?.url == "https://www.notion.so/FAKE#heading-1")
    // A legacy Confluence space link names the space with `key`: not a credential.
    #expect(ok("https://fake-team.atlassian.net/wiki/spaces/viewspace.action?key=FAKE")?.source == .confluence)
  }

  @Test("refused: not https, userinfo, IP literals (v4 in any spelling, v6), private names, other ports, Google, other sites, overlong, odd characters, credential parameters")
  func refused() {
    let cases: [(String, String)] = [
      ("", "링크를 넣어 주세요"),
      ("http://www.notion.so/FAKE", "https:// 로 시작하는 링크만 넣을 수 있어요"),
      ("ftp://www.notion.so/FAKE", "https:// 로 시작하는 링크만 넣을 수 있어요"),
      ("www.notion.so/FAKE", "https:// 로 시작하는 링크만 넣을 수 있어요"),
      ("https:/www.notion.so/FAKE", "링크 형식이 아니에요"),
      ("https:///www.notion.so", "링크 형식이 아니에요"),
      ("https://user:FAKE" + "@" + "fake-team.atlassian.net/wiki/x", "아이디나 비밀번호가 들어간 링크는 넣을 수 없어요"),
      ("https://fake-team.atlassian.net" + "@" + "evil.example.com/wiki/x", "아이디나 비밀번호가 들어간 링크는 넣을 수 없어요"),
      ("https://127.0.0.1/wiki/x", "IP 주소로 된 링크는 넣을 수 없어요"),
      ("https://127.1/wiki/x", "IP 주소로 된 링크는 넣을 수 없어요"),
      ("https://2130706433/wiki/x", "IP 주소로 된 링크는 넣을 수 없어요"),
      ("https://0x7f.0x0.0x0.0x1/wiki/x", "IP 주소로 된 링크는 넣을 수 없어요"),
      ("https://[::1]/wiki/x", "IP 주소로 된 링크는 넣을 수 없어요"),
      ("https://[fe80::1%25en0]:443/x", "IP 주소로 된 링크는 넣을 수 없어요"),
      ("https://localhost/wiki/x", "내부 주소(localhost · .local · 점 없는 이름 등)는 넣을 수 없어요"),
      ("https://fake-wiki.local/wiki/x", "내부 주소(localhost · .local · 점 없는 이름 등)는 넣을 수 없어요"),
      ("https://intranet/wiki/x", "내부 주소(localhost · .local · 점 없는 이름 등)는 넣을 수 없어요"),
      ("https://wiki.corp/x", "내부 주소(localhost · .local · 점 없는 이름 등)는 넣을 수 없어요"),
      ("https://www.notion.so:8443/FAKE", "443 이외의 포트는 쓸 수 없어요"),
      ("https://www.notion.so:/FAKE", "443 이외의 포트는 쓸 수 없어요"),
      ("https://docs.google.com/document/d/FAKE/edit", "Google Drive 커넥터를 claude.ai에서 연결해야 해요"),
      ("https://drive.google.com/file/d/FAKE/view", "Google Drive 커넥터를 claude.ai에서 연결해야 해요"),
      ("https://example.com/FAKE-page", "지금은 Notion·Confluence 링크만 가져올 수 있어요"),
      ("https://fake-team.atlassian.net/browse/FAKE-1", "지금은 Notion·Confluence 링크만 가져올 수 있어요"),
      ("https://fakenotion.so/FAKE", "지금은 Notion·Confluence 링크만 가져올 수 있어요"),
      ("https://www.notion.so.evil.example.com/FAKE", "지금은 Notion·Confluence 링크만 가져올 수 있어요"),
      ("https://www.notion.so./FAKE", "링크 형식이 아니에요"),
      ("https://www..notion.so/FAKE", "링크 형식이 아니에요"),
      ("https://-fake.notion.so/FAKE", "링크 형식이 아니에요"),
      ("https://www.nötion.so/FAKE", "링크 형식이 아니에요"),
      ("https://www.notion.so/FAKE page", "링크 형식이 아니에요"),
      ("https://www.notion.so/FAKE\u{200B}page", "링크 형식이 아니에요"),
      ("https://www.notion.so\\" + "@" + "evil.example.com/FAKE", "링크 형식이 아니에요"),
      ("https://www.notion.so/" + String(repeating: "x", count: 2100), "링크가 너무 길어요 (최대 2048자)"),
      ("https://www.notion.so/FAKE?token=FAKE123", "링크에 토큰이나 키로 보이는 값이 있어요 (token) · 빼고 다시 넣어 주세요"),
      ("https://www.notion.so/FAKE?pvs=4&Access_Token=FAKE", "링크에 토큰이나 키로 보이는 값이 있어요 (access_token) · 빼고 다시 넣어 주세요"),
      ("https://www.notion.so/FAKE#sig=FAKE", "링크에 토큰이나 키로 보이는 값이 있어요 (sig) · 빼고 다시 넣어 주세요"),
      ("https://www.notion.so/FAKE?%74oken=FAKE", "링크에 토큰이나 키로 보이는 값이 있어요 (token) · 빼고 다시 넣어 주세요"),
    ]
    for (url, want) in cases {
      #expect(DocLink.check(url) == .refuse(want), "\(url)")
    }
  }
}

@Suite("doc-import-link (save tool)")
struct DocLinkSaveTests {
  @Test("a link: meta.json only (pending, sourceURL, host as sourceName and title, chars 0), 0600 in 0700, nothing else")
  func stored() async throws {
    let w = try LinkSaveWorld()
    defer { w.remove() }
    let (r, _) = await w.save(w.linkOp(["url": .string("  HTTPS://WWW.NOTION.SO:443/fake-team/FAKE-design-0123456789abcdef0123456789abcdef ")]))
    #expect(r["ok"] == true, "\(r)")
    let id = try #require(r["id"]?.stringValue)
    #expect(DocsInbox.validID(id) && jsStartsWith(id, "20260616-052500-"))
    let dir = w.docDir(id)
    #expect(try FS.readdir(dir) == ["meta.json"], "no text.md until the digest fetches the page")
    #expect(w.mode(w.inbox) == "700" && w.mode(dir) == "700" && w.mode(JSPath.join(dir, "meta.json")) == "600")
    let m = try w.meta(id)
    #expect(m.status == .pending && m.sourceURL == notionURL && m.sourceName == "www.notion.so" && m.title == "www.notion.so" && m.chars == 0)
    #expect(m.kind == .design && m.project == w.label && m.date == "2026-06-15" && m.sourceExt == nil && m.summaryFile == nil && m.reason == nil)
    #expect(r["meta"] == m.json, "the reply carries the meta as written")
    #expect(try FS.readdir(w.inbox) == [id], "no hidden build folder left")
    // A title, the team folder, no date (the import day), a Confluence link.
    let (t, _) = await w.save(
      w.linkOp(["url": "https://fake-team.atlassian.net/wiki/spaces/FAKE/pages/1", "title": "  FAKE 회의록  ", "project": "_team", "date": nil, "docKind": "meeting"]))
    let tm = try w.meta(try #require(t["id"]?.stringValue))
    let day = jsLocalParts(1_781_587_500_000)
    #expect(tm.title == "FAKE 회의록" && tm.sourceName == "fake-team.atlassian.net" && tm.project == "_team" && tm.kind == .meeting)
    #expect(tm.date == "\(day.year)-\(jsPadStart(String(day.month), 2, "0"))-\(jsPadStart(String(day.day), 2, "0"))")
  }

  @Test("every field is checked like doc-import; a bad link never comes back in the reply; nothing written for a refusal")
  func validation() async throws {
    let w = try LinkSaveWorld()
    defer { w.remove() }
    let cases: [(JSObject, String)] = [
      (["url": nil], "링크를 넣어 주세요"),
      (["url": 7], "링크를 넣어 주세요"),
      (["url": "http://www.notion.so/FAKE-secretish-path"], "https:// 로 시작하는 링크만 넣을 수 있어요"),
      (["url": "https://127.0.0.1/wiki/x"], "IP 주소로 된 링크는 넣을 수 없어요"),
      (["url": "https://[::1]/x"], "IP 주소로 된 링크는 넣을 수 없어요"),
      (["url": "https://localhost/x"], "내부 주소(localhost · .local · 점 없는 이름 등)는 넣을 수 없어요"),
      (["url": "https://fake.local/x"], "내부 주소(localhost · .local · 점 없는 이름 등)는 넣을 수 없어요"),
      (["url": .string("https://user:FAKE" + "@" + "www.notion.so/x")], "아이디나 비밀번호가 들어간 링크는 넣을 수 없어요"),
      (["url": "https://www.notion.so:8443/x"], "443 이외의 포트는 쓸 수 없어요"),
      (["url": "https://docs.google.com/document/d/FAKE/edit"], "Google Drive 커넥터를 claude.ai에서 연결해야 해요"),
      (["url": "https://example.com/FAKE"], "지금은 Notion·Confluence 링크만 가져올 수 있어요"),
      (["url": .string("https://www.notion.so/" + String(repeating: "x", count: 2100))], "링크가 너무 길어요 (최대 2048자)"),
      (["title": "한 줄\n두 줄"], "제목은 한 줄, 200자 안으로 적어 주세요"),
      (["title": .string(String(repeating: "가", count: 201))], "제목은 한 줄, 200자 안으로 적어 주세요"),
      (["title": 7], "제목은 한 줄, 200자 안으로 적어 주세요"),
      (["docKind": "diary"], "자료 종류를 골라 주세요 (설계 문서 · 회의록 · 자료)"),
      (["date": "2026-02-30"], "날짜는 YYYY-MM-DD 형식으로 적어 주세요"),
      (["project": "someone-else"], "작업 프로젝트를 골라 주세요 (목록에 없는 프로젝트예요)"),
      (["project": "../work-example-repo"], "작업 프로젝트를 골라 주세요 (목록에 없는 프로젝트예요)"),
    ]
    for (fields, want) in cases {
      let (r, raw) = await w.save(w.linkOp(fields))
      #expect(r == ["ok": false, "error": .string(want)], "\(fields.keys): \(r)")
      #expect(!raw.contains("secretish") && !raw.contains("notion.so/"), "the link never comes back")
    }
    #expect(((try? FS.readdir(w.inbox)) ?? []).isEmpty, "nothing written")
  }

  @Test("a secret in the link or the title is refused by category; the value never comes back")
  func secrets() async throws {
    let w = try LinkSaveWorld()
    defer { w.remove() }
    let env = ["FAKE_API_KEY": linkKnownSecret]
    for (fields, category) in [
      (["url": .string("https://www.notion.so/fake-team/\(linkToken)")], "token-pattern"),
      (["url": .string("https://fake-team.atlassian.net/wiki/\(linkKnownSecret)")], "known-secret"),
      (["title": .string("FAKE \(linkKnownSecret)")], "known-secret"),
    ] as [(JSObject, String)] {
      let (r, raw) = await w.save(w.linkOp(fields), env: env)
      #expect(r == ["ok": false, "error": .string("저장 안 함 · 비밀값으로 보이는 문자열 (\(category)) · 빼고 다시 넣어 주세요")], "\(r)")
      #expect(!raw.contains("FAKE0000") && !raw.contains(linkKnownSecret))
    }
    #expect(((try? FS.readdir(w.inbox)) ?? []).isEmpty)
  }

  @Test("NFC at import: doc-import's title, file name and text, and a link's title, are stored precomposed")
  func nfc() async throws {
    let w = try LinkSaveWorld()
    defer { w.remove() }
    let nfd = { (s: String) in s.decomposedStringWithCanonicalMapping }
    let (a, _) = await w.save([
      "kind": "doc-import", "title": .string(nfd("FAKE 설계")), "docKind": "design", "project": .string(w.label), "date": "2026-06-15",
      "sourceName": .string(nfd("설계.md")), "text": .string(nfd("FAKE 한글 본문\n")),
    ])
    let id = try #require(a["id"]?.stringValue, "\(a)")
    let m = try w.meta(id)
    #expect(m.title.unicodeScalars.elementsEqual("FAKE 설계".unicodeScalars) && m.sourceName.unicodeScalars.elementsEqual("설계.md".unicodeScalars))
    #expect(try FS.readFile(JSPath.join(w.docDir(id), "text.md")) == Array("FAKE 한글 본문\n".precomposedStringWithCanonicalMapping.utf8))
    #expect(m.chars == jsLength("FAKE 한글 본문\n"))
    let (b, _) = await w.save(w.linkOp(["title": .string(nfd("FAKE 회의"))]))
    #expect(try w.meta(try #require(b["id"]?.stringValue)).title.unicodeScalars.elementsEqual("FAKE 회의".unicodeScalars))
  }

  @Test("doc-delete takes a link document back before and after its page came in")
  func delete() async throws {
    let w = try LinkSaveWorld()
    defer { w.remove() }
    let (r, _) = await w.save(w.linkOp())
    let id = try #require(r["id"]?.stringValue)
    #expect(await w.save(["kind": "doc-delete", "id": .string(id)]).0 == ["ok": true, "removed": [.string("state/docs/\(id)")]])
    #expect(!FS.exists(w.docDir(id)))
    let (r2, _) = await w.save(w.linkOp())
    let id2 = try #require(r2["id"]?.stringValue)
    try FS.writeFile(JSPath.join(w.docDir(id2), "text.md"), "FAKE 가져온 본문\n", mode: 0o600)  // as the digest leaves it
    #expect(await w.save(["kind": "doc-delete", "id": .string(id2)]).0 == ["ok": true, "removed": [.string("state/docs/\(id2)")]])
    #expect(!FS.exists(w.docDir(id2)))
  }
}
