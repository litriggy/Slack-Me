// private/knowledge-hub (agent D): the save tool's doc-import / doc-delete ops and the knowledge folder's location check
// on config saves. Scratch data roots and FAKE data only; a fixture HOME (or, for the location verdicts, a home path that
// is never created: every temp dir lies under /var, which the location check refuses as a system folder).
import Foundation
import SlackMePack
import SlackMeTesting
import Testing

/// Token-shaped and secret-shaped values, built at run time (no scanner mistakes this file for a leak).
private let docToken = "gh" + "p_" + "FAKE" + String(repeating: "0", count: 32)
private let docKnownSecret = "fake-api-key-value-FAKE-000111"

/// The fixture data root with one work project (~/work/example-repo under a fixture HOME) in its config.
private struct DocWorld {
  let data: TempDataRoot
  let home: String
  let clock = FakeClock(1_781_587_500_000)  // 2026-06-16T05:25:00Z

  init(home: String? = nil, hub: JSONValue? = nil, projects: [String] = ["~/work/example-repo"]) throws {
    data = try TempDataRoot()
    self.home = home ?? JSPath.join(data.base, "home")
    if home == nil { try FS.mkdirp(JSPath.join(self.home, "work", "example-repo")) }
    var cfg = try JSONParser.parse(try FS.readText(data.paths.configFile)).objectValue!
    var k = cfg["knowledge"]?.objectValue ?? [:]
    k["chatDecisions"] = ["projects": .array(projects.map { .string($0) })]
    cfg["knowledge"] = .object(k)
    if let hub { cfg["hub"] = hub }
    try FS.writeFile(data.paths.configFile, JSONWriter.stringify(.object(cfg), indent: 2) + "\n")
  }

  let label = "work-example-repo"
  var inbox: String { JSPath.join(data.paths.stateDir, "docs") }
  func docDir(_ id: String) -> String { JSPath.join(inbox, id) }
  func mode(_ p: String) -> String { String(try! FS.stat(p).mode & 0o777, radix: 8) }
  var configSha: String { sha256Hex(bytes: try! FS.readFile(data.paths.configFile)) }

  func save(_ op: JSONValue, env: [String: String] = [:]) async -> (JSObject, String) {
    let ctx = Save.Context(paths: data.paths, env: data.env(env), home: home, clock: clock, guardBinary: "/nonexistent/slackme-guard")
    let line = await Save.handle(Array(JSONWriter.stringify(op).utf8), ctx)
    return ((try? JSONParser.parse(line))?.objectValue ?? JSObject(), line)
  }

  func importOp(_ fields: JSObject = [:]) -> JSONValue {
    var o: JSObject = [
      "kind": "doc-import", "title": "FAKE 설계: 캐시 계층", "docKind": "design", "project": .string(label), "date": "2026-06-15",
      "sourceName": "fake-design.md", "text": "# FAKE 설계\n캐시는 매번 조회로 바꾼다.\n",
    ]
    for (k, v) in fields { o[k] = v }
    return .object(o)
  }

  func remove() {
    data.remove()
    FS.rm(home, recursive: true)
  }
}

private func strings(_ v: JSONValue?) -> [String] { (v?.arrayValue ?? []).compactMap(\.stringValue) }

@Suite("doc-import / doc-delete (save tool)")
struct DocImportTests {
  @Test("doc-import: every field is checked; nothing is written for a refused request")
  func validation() async throws {
    let w = try DocWorld()
    defer { w.remove() }
    let cases: [(JSObject, String)] = [
      (["title": "  "], "제목을 적어 주세요"),
      (["title": "한 줄\n두 줄"], "제목은 한 줄, 200자 안으로 적어 주세요"),
      (["title": .string(String(repeating: "가", count: 201))], "제목은 한 줄, 200자 안으로 적어 주세요"),
      (["docKind": "diary"], "자료 종류를 골라 주세요 (설계 문서 · 회의록 · 자료)"),
      (["docKind": nil], "자료 종류를 골라 주세요 (설계 문서 · 회의록 · 자료)"),
      (["date": "2026-02-30"], "날짜는 YYYY-MM-DD 형식으로 적어 주세요"),
      (["date": "2026/06/15"], "날짜는 YYYY-MM-DD 형식으로 적어 주세요"),
      (["date": "../../x"], "날짜는 YYYY-MM-DD 형식으로 적어 주세요"),
      (["date": 20260615], "날짜는 YYYY-MM-DD 형식으로 적어 주세요"),
      (["sourceName": ""], "파일 이름을 확인해 주세요"),
      (["sourceName": "a\tb.md"], "파일 이름을 확인해 주세요"),
      (["text": " \n "], "내용이 비어 있어요"),
      (["text": .string(String(repeating: "x", count: DocsInbox.maxTextChars + 1))], "내용이 너무 길어요 (최대 40만 자)"),
      (["sourceBase64": "aGVsbG8=", "sourceExt": "exe"], "이 형식의 원본은 넣을 수 없어요 (md · txt · pdf · docx · rtf · html)"),
      (["sourceBase64": "@@not base64@@", "sourceExt": "md"], "원본 파일을 읽지 못했어요"),
      (["sourceBase64": 7, "sourceExt": "md"], "원본 파일을 읽지 못했어요"),
      (["project": "someone-else"], "작업 프로젝트를 골라 주세요 (목록에 없는 프로젝트예요)"),
      (["project": "../work-example-repo"], "작업 프로젝트를 골라 주세요 (목록에 없는 프로젝트예요)"),
    ]
    for (fields, want) in cases {
      let (r, _) = await w.save(w.importOp(fields))
      #expect(r == ["ok": false, "error": .string(want)], "\(fields.keys): \(r)")
    }
    #expect(((try? FS.readdir(w.inbox)) ?? []).isEmpty, "nothing written")
  }

  @Test("doc-import: a secret in the text, title or file name is refused by category; the value never comes back")
  func secrets() async throws {
    let w = try DocWorld()
    defer { w.remove() }
    let env = ["FAKE_API_KEY": docKnownSecret]
    for (fields, category) in [
      (["text": .string("배포 토큰: \(docToken)\n")], "token-pattern"),
      (["text": .string("키 \(docKnownSecret) 사용")], "known-secret"),
      (["title": .string("FAKE \(docKnownSecret)")], "known-secret"),
      (["sourceName": .string("\(docToken).md")], "token-pattern"),
    ] as [(JSObject, String)] {
      let (r, raw) = await w.save(w.importOp(fields), env: env)
      #expect(r == ["ok": false, "error": .string("저장 안 함 · 비밀값으로 보이는 문자열 (\(category)) · 빼고 다시 넣어 주세요")], "\(r)")
      #expect(!raw.contains("FAKE0000") && !raw.contains(docKnownSecret), "the value never comes back")
    }
    #expect(((try? FS.readdir(w.inbox)) ?? []).isEmpty, "nothing written")
    // A private term is not the save tool's call: the digest rejects such a document (owner-only until then).
    let (ok, _) = await w.save(w.importOp(["text": "fakeprivateword 메모"]), env: ["PRIVATE_TERMS": "fakeprivateword"])
    #expect(ok["ok"] == true, "\(ok)")
  }

  @Test("doc-import: state/docs/<id>/ 0700 with meta.json, text.md and source.<ext> 0600, meta pending; today when no date")
  func filesAndModes() async throws {
    let w = try DocWorld()
    defer { w.remove() }
    let source = Array("# 원본 FAKE\n".utf8)
    let text = "# FAKE 회의록\n- 결정: 주간 배포\n"
    let (r, _) = await w.save(
      w.importOp(["docKind": "meeting", "text": .string(text), "sourceBase64": .string(Data(source).base64EncodedString()), "sourceExt": ".MD",
                  "sourceName": "/Users/someone/Desktop/fake-meeting.md"]))
    #expect(r["ok"] == true, "\(r)")
    let id = try #require(r["id"]?.stringValue)
    #expect(DocsInbox.validID(id) && jsStartsWith(id, "20260616-052500-"), "\(id)")
    let dir = w.docDir(id)
    #expect(w.mode(w.inbox) == "700" && w.mode(dir) == "700")
    #expect(try FS.readdir(dir).sorted() == ["meta.json", "source.md", "text.md"])
    for f in ["meta.json", "source.md", "text.md"] { #expect(w.mode(JSPath.join(dir, f)) == "600", "\(f)") }
    #expect(try FS.readText(JSPath.join(dir, "text.md")) == text)
    #expect(try FS.readFile(JSPath.join(dir, "source.md")) == source)
    let meta = DocMeta(json: try JSONParser.parse(try FS.readText(JSPath.join(dir, "meta.json"))))
    #expect(meta.id == id && meta.status == .pending && meta.kind == .meeting && meta.project == w.label && meta.date == "2026-06-15")
    #expect(meta.sourceName == "fake-meeting.md" && meta.sourceExt == "md" && meta.chars == jsLength(text) && meta.addedAt == 1_781_587_500_000)
    #expect(meta.summaryFile == nil && meta.reason == nil)
    #expect(r["meta"] == meta.json, "the reply carries the meta as written")
    #expect(try FS.readdir(w.inbox) == [id], "no hidden build folder left")

    // Pasted text, no date, the team folder: no original, the import day (local time) as the date.
    let (p, _) = await w.save(w.importOp(["date": nil, "project": "_team", "sourceName": "붙여넣기", "docKind": "other"]))
    let pid = try #require(p["id"]?.stringValue)
    let pm = DocMeta(json: try JSONParser.parse(try FS.readText(JSPath.join(w.docDir(pid), "meta.json"))))
    let day = jsLocalParts(1_781_587_500_000)
    #expect(pm.date == "\(day.year)-\(jsPadStart(String(day.month), 2, "0"))-\(jsPadStart(String(day.day), 2, "0"))")
    #expect(pm.project == "_team" && pm.sourceExt == nil && pm.kind == .other)
    #expect(try FS.readdir(w.docDir(pid)).sorted() == ["meta.json", "text.md"])
  }

  @Test("doc-import: what a crashed import left behind goes after ten minutes; a fresh one stays")
  func leftovers() async throws {
    let w = try DocWorld()
    defer { w.remove() }
    try FS.mkdirp(w.inbox, mode: 0o700)
    func leftover(_ name: String, ageMs: Int) throws -> String {
      let p = JSPath.join(w.inbox, name)
      try FS.mkdirp(p)
      try FS.writeFile(JSPath.join(p, "text.md"), "FAKE 남은 사본\n")
      let sec = (w.clock.nowMs() - ageMs) / 1000
      var times = [timeval(tv_sec: sec, tv_usec: 0), timeval(tv_sec: sec, tv_usec: 0)]
      _ = utimes(p, &times)
      return p
    }
    let old = try leftover(".import-20260101-000000-abcdef-1", ageMs: 11 * 60_000)
    let fresh = try leftover(".import-20260101-000000-abcdee-2", ageMs: 60_000)
    #expect(await w.save(w.importOp()).0["ok"] == true)
    #expect(!FS.exists(old) && FS.exists(fresh))
  }

  @Test("doc-delete: the folder and every summary naming the document go; other files stay; bad ids are refused")
  func delete() async throws {
    let base = try TempDataRoot.makeTempDir("slackme-hub-")
    defer { FS.rm(base, recursive: true) }
    let root = JSPath.join(base, "kb")
    let w = try DocWorld(hub: ["enabled": true, "dir": .string(root)])
    defer { w.remove() }
    let (r, _) = await w.save(w.importOp())
    let id = try #require(r["id"]?.stringValue)
    let other = "20260101-000000-abcdef"
    func summary(_ name: String, id: String, label: String? = nil) throws -> String {
      let docs = JSPath.join(root, label ?? w.label, "docs")
      try FS.mkdirp(docs)
      let p = JSPath.join(docs, name)
      try FS.writeFile(p, "# FAKE 요약\n" + DocSummaryFile.metaLine(kind: .design, date: "2026-06-15", project: label ?? w.label, id: id) + "\n\n## 요약\nFAKE\n")
      return p
    }
    let mine = try summary("2026-06-15-fake.md", id: id)
    let stray = try summary("2026-06-15-fake-2.md", id: id, label: "_team")  // written by a digest racing the delete
    let theirs = try summary("2026-06-15-other.md", id: other)
    let handMade = JSPath.join(root, w.label, "docs", "notes.md")
    try FS.writeFile(handMade, "# 직접 넣은 메모\n자료 id: \(id)\n")
    let outside = JSPath.join(base, "outside.md")
    try FS.writeFile(outside, "# FAKE\n" + DocSummaryFile.metaLine(kind: .design, date: "2026-06-15", project: "x", id: id) + "\n")
    // As the digest leaves it: done, the summary relative to the root it wrote under.
    let metaFile = JSPath.join(w.docDir(id), "meta.json")
    var meta = try JSONParser.parse(try FS.readText(metaFile)).objectValue!
    meta["status"] = "done"
    meta["summaryFile"] = .string("\(w.label)/docs/2026-06-15-fake.md")
    meta["summaryRoot"] = .string(root)
    try FS.writeFile(metaFile, JSONWriter.stringify(.object(meta)))

    #expect(await w.save(["kind": "doc-delete", "id": "../x"]).0 == ["ok": false, "error": "자료 id 형식이 아니에요"])
    #expect(await w.save(["kind": "doc-delete"]).0 == ["ok": false, "error": "자료 id 형식이 아니에요"])
    let (d, _) = await w.save(["kind": "doc-delete", "id": .string(id)])
    #expect(d["ok"] == true, "\(d)")
    #expect(strings(d["removed"]) == ["state/docs/\(id)", "\(w.label)/docs/2026-06-15-fake.md", "_team/docs/2026-06-15-fake-2.md"])
    #expect(!FS.exists(w.docDir(id)) && !FS.exists(mine) && !FS.exists(stray))
    #expect(FS.exists(theirs) && FS.exists(handMade) && FS.exists(outside), "another document's summary, a hand-made file and anything outside stay")
    #expect(await w.save(["kind": "doc-delete", "id": .string(id)]).0 == ["ok": true, "removed": []], "deleting again is a no-op")

    // A summaryFile pointing out of the root is never followed, even when the file there names the document.
    let (r2, _) = await w.save(w.importOp())
    let id2 = try #require(r2["id"]?.stringValue)
    try FS.writeFile(outside, "# FAKE\n" + DocSummaryFile.metaLine(kind: .design, date: "2026-06-15", project: "x", id: id2) + "\n")
    let metaFile2 = JSPath.join(w.docDir(id2), "meta.json")
    var meta2 = try JSONParser.parse(try FS.readText(metaFile2)).objectValue!
    meta2["summaryFile"] = "../outside.md"
    try FS.writeFile(metaFile2, JSONWriter.stringify(.object(meta2)))
    let (d2, _) = await w.save(["kind": "doc-delete", "id": .string(id2)])
    #expect(strings(d2["removed"]) == ["state/docs/\(id2)"] && FS.exists(outside))
  }

  @Test("DocSummaryFile: the second line names the document; anything else is not ours")
  func summaryMarker() throws {
    let base = try TempDataRoot.makeTempDir("slackme-hub-")
    defer { FS.rm(base, recursive: true) }
    let id = "20261216-131500-abcdef"
    let line = DocSummaryFile.metaLine(kind: .meeting, date: "2026-12-16", project: "_team", id: id)
    #expect(line == "- 종류: 회의록 · 날짜: 2026-12-16 · 프로젝트: _team · 자료 id: 20261216-131500-abcdef")
    let f = JSPath.join(base, "a.md")
    for (text, want) in [
      ("# t\n\(line)\n", id), ("# t\n\(line)", id), ("\(line)\n# t\n", nil), ("# t\n- 종류: 회의록 · 자료 id: ../x\n", nil), ("", nil),
    ] as [(String, String?)] {
      try FS.writeFile(f, text)
      #expect(DocSummaryFile.id(atPath: f) == want, "\(text)")
    }
    #expect(DocSummaryFile.validDate("2028-02-29") && !DocSummaryFile.validDate("2027-02-29") && !DocSummaryFile.validDate("2026-13-01"))
    #expect(!DocSummaryFile.validDate("２０２６-01-01") && !DocSummaryFile.validDate("2026-1-01"))
  }
}

@Suite("config save: the knowledge folder's location (hub)")
struct HubConfigSaveTests {
  /// A home that is never created (outside /var, so the location check can answer ok or warn).
  static let home = "/Users/slackme-fake-home-FAKE"

  fileprivate func patch(_ w: DocWorld, _ changes: [JSONValue], confirmed: [JSONValue] = ["hub"]) async -> JSObject {
    await w.save(["kind": "config", "mode": "patch", "baseSha": .string(w.configSha), "changes": .array(changes), "confirmedPaths": .array(confirmed)]).0
  }

  fileprivate func hub(_ w: DocWorld) throws -> JSONValue? { try JSONParser.parse(try FS.readText(w.data.paths.configFile))["hub"] }

  @Test("a hub change is checked against the new config: a bad folder is refused with the check's words, Dropbox is warned")
  func verdicts() async throws {
    let w = try DocWorld(home: Self.home)
    defer { w.data.remove() }
    let ok = await patch(w, [["path": ["hub", "enabled"], "value": true], ["path": ["hub", "dir"], "value": "~/SlackMe/knowledge"]])
    #expect(ok["ok"] == true && ok["warnings"] == [], "\(ok)")
    let cloud = await patch(w, [["path": ["hub", "dir"], "value": "~/Dropbox/kb"]])
    #expect(cloud["ok"] == true, "\(cloud)")
    #expect(strings(cloud["warnings"]) == ["hub.dir: 클라우드에 동기화되는 폴더예요 · 회사 자료가 클라우드에도 올라가요"])
    #expect(try hub(w)?["dir"] == "~/Dropbox/kb")
    for (dir, want) in [
      ("kb", "폴더 위치는 ~/ 또는 / 로 시작하는 경로여야 해요"),
      ("~/My KB", "폴더 경로에 공백이나 특수 문자가 있으면 안 돼요"),
      ("~/work/example-repo/kb", "작업 프로젝트 폴더 안이나 그 위는 쓸 수 없어요"),
      ("~/work", "작업 프로젝트 폴더 안이나 그 위는 쓸 수 없어요"),
      ("~/.claude/kb", "~/.claude 안은 쓸 수 없어요"),
      ("~/", "홈 폴더나 그 위 폴더는 쓸 수 없어요"),
      ("/System/kb", "시스템 폴더나 외장 디스크는 쓸 수 없어요"),
    ] {
      let before = w.configSha
      let r = await patch(w, [["path": ["hub", "dir"], "value": .string(dir)]])
      #expect(r == ["ok": false, "error": .string(want)], "\(dir): \(r)")
      #expect(w.configSha == before, "\(dir): not written")
    }
    // Inside the data root (here under /var, so the system-folder rule answers first): refused either way.
    #expect(await patch(w, [["path": ["hub", "dir"], "value": .string(JSPath.join(w.data.paths.dataRoot, "kb"))]])["ok"] == false)
    // A new project root that would contain the folder, saved together with a hub change: checked against the NEW list.
    let both = await patch(
      w, [["path": ["hub", "dir"], "value": "~/kb"], ["path": ["knowledge", "chatDecisions", "projects"], "value": ["~/kb/repo"]]],
      confirmed: ["hub", "knowledge.chatDecisions.projects"])
    #expect(both == ["ok": false, "error": "작업 프로젝트 폴더 안이나 그 위는 쓸 수 없어요"], "\(both)")
  }

  @Test("not checked when nothing under hub changes, or when the folder is turned off where it is; checked when it moves")
  func onlyHubChanges() async throws {
    let w = try DocWorld(home: Self.home, hub: ["enabled": true, "dir": "kb"])  // a hand-edited bad folder
    defer { w.data.remove() }
    let other = await patch(w, [["path": ["answer", "timeoutSec"], "value": 400]], confirmed: [])
    #expect(other["ok"] == true, "an unrelated change is not held up: \(other)")
    let off = await patch(w, [["path": ["hub", "enabled"], "value": false]])
    #expect(off["ok"] == true && off["warnings"] == [], "turning it off always saves: \(off)")
    let moved = await patch(w, [["path": ["hub", "dir"], "value": "relative/kb"]])
    #expect(moved == ["ok": false, "error": "폴더 위치는 ~/ 또는 / 로 시작하는 경로여야 해요"], "a new place is checked even while off: \(moved)")
    let on = await patch(w, [["path": ["hub", "enabled"], "value": true]])
    #expect(on == ["ok": false, "error": "폴더 위치는 ~/ 또는 / 로 시작하는 경로여야 해요"], "turning it on checks the place: \(on)")
    let unconfirmed = await patch(w, [["path": ["hub", "dir"], "value": "~/kb"]], confirmed: [])
    #expect(unconfirmed["needsConfirm"] == ["hub.dir"], "still a risky path: \(unconfirmed)")
  }
}
