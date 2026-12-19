// Agent D (private/knowledge-hub/PLAN.md §3.2): the save tool's doc-import / doc-delete ops (Swift only).
//   {"kind":"doc-import","title","docKind":"design|meeting|other","project":"<label>|_team","date"?:"YYYY-MM-DD",
//    "sourceName","text","sourceBase64"?,"sourceExt"?}  → {"ok":true,"id","meta":{…}} | {"ok":false,"error"}
//   {"kind":"doc-delete","id"}                           → {"ok":true,"removed":[…]} | {"ok":false,"error"}
// Both run under the save lock (Save.handle). doc-import checks every field (DocsInbox's sizes and original types, the
// project among the work projects that exist here or _team), refuses a title, file name or text carrying a secret (the
// reply names the category, never the value; a private term is the digest's call: it rejects such a document) and
// writes state/docs/<id>/{text.md, source.<ext>, meta.json}: 0600 files in 0700 folders, built in a hidden folder
// beside it and renamed into place, so the digest never sees half a document. doc-delete removes that folder first (a
// digest that finishes later finds it gone and takes its own summary back), then every summary in the knowledge folder
// that names the document on its second line: meta.summaryFile (only inside the folder root) and any other under
// <root>/<label>/docs/, in the root it was written to and the configured one. Replies never carry document text.
import Darwin
import Foundation

extension Save {
  static func importDoc(_ op: JSObject, _ ctx: Context) async throws -> JSObject {
    func refuse(_ e: String) -> JSObject { ["ok": false, "error": .string(e)] }
    // Title, file name and text are kept in NFC (PLAN §10 M3): one spelling for the private-term and secret checks.
    func nfc(_ s: String) -> String { s.precomposedStringWithCanonicalMapping }
    let title = jsTrim(nfc(op["title"]?.stringValue ?? ""))
    if title.isEmpty { return refuse("제목을 적어 주세요") }
    if jsLength(title) > DocImport.maxTitle || !DocImport.oneLine(title) { return refuse("제목은 한 줄, \(DocImport.maxTitle)자 안으로 적어 주세요") }
    guard let kind = op["docKind"]?.stringValue.flatMap({ DocMeta.Kind(rawValue: $0) }) else {
      return refuse("자료 종류를 골라 주세요 (설계 문서 · 회의록 · 자료)")
    }
    let date: String
    switch op["date"] {
    case nil, .null?: date = DocImport.today(ctx.clock.nowMs())
    case let .string(d)? where jsTrim(d).isEmpty: date = DocImport.today(ctx.clock.nowMs())
    case let .string(d)? where DocSummaryFile.validDate(jsTrim(d)): date = jsTrim(d)
    default: return refuse("날짜는 YYYY-MM-DD 형식으로 적어 주세요")
    }
    let sourceName = JSPath.basename(jsTrim(nfc(op["sourceName"]?.stringValue ?? "")))
    if sourceName.isEmpty || jsLength(sourceName) > DocImport.maxSourceName || !DocImport.oneLine(sourceName) {
      return refuse("파일 이름을 확인해 주세요")
    }
    guard case let .string(raw)? = op["text"] else { return refuse("내용이 비어 있어요") }
    let text = nfc(raw)
    if jsTrim(text).isEmpty { return refuse("내용이 비어 있어요") }
    if jsLength(text) > DocsInbox.maxTextChars { return refuse("내용이 너무 길어요 (최대 \(DocsInbox.maxTextChars / 10_000)만 자)") }
    var source: (ext: String, bytes: [UInt8])?
    switch op["sourceBase64"] {
    case nil, .null?: source = nil
    case let .string(b64)?:
      var ext = jsToLowerCase(jsTrim(op["sourceExt"]?.stringValue ?? ""))
      if jsStartsWith(ext, ".") { ext = jsSlice(ext, 1) }
      guard DocsInbox.sourceExts.contains(ext) else { return refuse("이 형식의 원본은 넣을 수 없어요 (md · txt · pdf · docx · rtf · html)") }
      let tooBig = refuse("원본 파일이 너무 커요 (최대 \(DocsInbox.maxSourceBytes >> 20)MB)")
      if b64.utf8.count > (DocsInbox.maxSourceBytes + 2) / 3 * 4 { return tooBig }
      guard let data = Data(base64Encoded: b64) else { return refuse("원본 파일을 읽지 못했어요") }
      if data.count > DocsInbox.maxSourceBytes { return tooBig }
      source = data.isEmpty ? nil : (ext, Array(data))
    default: return refuse("원본 파일을 읽지 못했어요")
    }
    let cfg: Config
    do { cfg = try ConfigLoader.load(file: ctx.paths.configFile) } catch { return refuse("설정을 읽지 못했어요 · 설정을 먼저 고쳐 주세요") }
    let project = jsTrim(op["project"]?.stringValue ?? "")
    let labels = HubProjects.list(cfg, home: ctx.home).map(\.label) + [HubLayout.teamLabel]
    guard labels.contains(where: { jsStrictEquals($0, project) }) else { return refuse("작업 프로젝트를 골라 주세요 (목록에 없는 프로젝트예요)") }
    // Whatever goes to the model or into the folder later: no secret (the configured ones and token shapes).
    let parts = try await packParts(ctx, configFile: ctx.paths.configFile)
    let secrets = Egress.knownSecrets(env: ctx.env, secretFileEnvs: parts.info.secretFileEnvs, home: ctx.home)
    for v in [title, sourceName, text] {
      if let p = Egress.problem(v, secrets: secrets, privateTerms: []) { return refuse("저장 안 함 · 비밀값으로 보이는 문자열 (\(p)) · 빼고 다시 넣어 주세요") }
    }

    let now = ctx.clock.nowMs()
    let inbox = DocsInbox.dir(stateDir: ctx.paths.stateDir)
    do {
      try DocImport.privateDir(inbox)
      // What an import that crashed left behind (a copy of its text): gone after ten minutes.
      for name in (try? FS.readdir(inbox)) ?? [] where jsStartsWith(name, ".import-") {
        let p = JSPath.join(inbox, name)
        if let st = try? FS.stat(p), Double(now) - st.mtimeMs > 600_000 { FS.rm(p, recursive: true) }
      }
      var id = DocImport.newID(now)
      var tries = 0
      while FS.exists(DocsInbox.docDir(stateDir: ctx.paths.stateDir, id: id)) {
        tries += 1
        if tries > 20 { return refuse("자료를 저장하지 못했어요 · 잠시 후 다시 해 주세요") }
        id = DocImport.newID(now)
      }
      let meta = DocMeta(
        id: id, title: title, kind: kind, project: project, date: date, addedAt: Double(now), sourceName: sourceName, sourceExt: source?.ext,
        chars: jsLength(text))
      let tmp = JSPath.join(inbox, ".import-\(id)-\(ctx.pid)")
      FS.rm(tmp, recursive: true)
      defer { FS.rm(tmp, recursive: true) }
      try DocImport.privateDir(tmp)
      try writeAtomic(JSPath.join(tmp, DocsInbox.text), Array(text.utf8), mode: 0o600, ctx)
      if let s = source { try writeAtomic(JSPath.join(tmp, DocsInbox.source(ext: s.ext)), s.bytes, mode: 0o600, ctx) }
      try writeAtomic(JSPath.join(tmp, DocsInbox.meta), Array((JSONWriter.stringify(meta.json, indent: 2) + "\n").utf8), mode: 0o600, ctx)
      try FS.rename(tmp, DocsInbox.docDir(stateDir: ctx.paths.stateDir, id: id))
      return ["ok": true, "id": .string(id), "meta": meta.json]
    } catch {
      // Never the error's own text: it names paths, and the reply goes to the app as is.
      return refuse("자료를 저장하지 못했어요 · 디스크 공간과 권한을 확인해 주세요")
    }
  }

  static func deleteDoc(_ op: JSObject, _ ctx: Context) throws -> JSObject {
    guard case let .string(id)? = op["id"], DocsInbox.validID(id) else { return ["ok": false, "error": "자료 id 형식이 아니에요"] }
    let folder = DocsInbox.docDir(stateDir: ctx.paths.stateDir, id: id)
    let meta = (try? FS.readText(JSPath.join(folder, DocsInbox.meta))).flatMap { try? JSONParser.parse($0) }
    // Where its summary can be: the folder root the digest wrote it under, and the configured one (hub.dir may have moved).
    var roots: [String] = []
    if let r = meta?["summaryRoot"]?.stringValue, JSPath.isAbsolute(r) { roots.append(JSPath.resolve([r], cwd: "/")) }
    if let cfg = try? ConfigLoader.load(file: ctx.paths.configFile), let r = HubLayout.root(cfg.hub, home: ctx.home), !roots.contains(r) {
      roots.append(r)
    }
    var removed: [String] = []
    if FS.exists(folder) {
      for _ in 0..<3 where FS.exists(folder) { FS.rm(folder, recursive: true) }
      if FS.exists(folder) { return ["ok": false, "error": "자료 폴더를 지우지 못했어요 · 다시 해 주세요"] }
      removed.append("state/docs/\(id)")
    }
    let home = JSPath.resolve([ctx.home], cwd: "/")
    for root in roots where root != "/" && root != home && !jsStartsWith(home, root + "/") {
      for rel in DocSummaryFile.files(root: root, naming: id, also: meta?["summaryFile"]?.stringValue) {
        FS.rm(JSPath.join(root, rel))
        removed.append(rel)
      }
    }
    return ["ok": true, "removed": .array(removed.map { .string($0) })]
  }
}

/// doc-import's checks and names.
enum DocImport {
  static let maxTitle = 200
  static let maxSourceName = 255

  /// One plain line: no control character (line breaks, tabs, …) and no line or paragraph separator.
  static func oneLine(_ s: String) -> Bool {
    !s.unicodeScalars.contains { $0.properties.generalCategory == .control || $0 == "\u{2028}" || $0 == "\u{2029}" }
  }

  /// "YYYY-MM-DD", the import day in local time.
  static func today(_ ms: Int) -> String {
    let p = jsLocalParts(ms)
    return "\(p.year)-\(jsPadStart(String(p.month), 2, "0"))-\(jsPadStart(String(p.day), 2, "0"))"
  }

  /// "YYYYMMDD-HHMMSS-<6 hex>" (UTC: sorts by import time, whatever the time zone), matching DocsInbox.validID.
  static func newID(_ ms: Int) -> String {
    let iso = jsISOString(ms)  // 2026-12-16T04:45:00.000Z
    let day = jsSlice(iso, 0, 4) + jsSlice(iso, 5, 7) + jsSlice(iso, 8, 10)
    let time = jsSlice(iso, 11, 13) + jsSlice(iso, 14, 16) + jsSlice(iso, 17, 19)
    return "\(day)-\(time)-\(jsPadStart(String(UInt32.random(in: 0...0xFF_FFFF), radix: 16), 6, "0"))"
  }

  /// A folder of ours, 0700 whatever the umask.
  static func privateDir(_ dir: String) throws {
    try FS.mkdirp(dir, mode: 0o700)
    if chmod(dir, 0o700) != 0 { throw FS.failure(errno, "chmod", dir) }
  }
}

/// The summaries the digest writes (<root>/<label>/docs/<date>-<slug>.md): "# <title>", then the line below, then the
/// sections. The second line names the document, which is how doc-delete finds a summary and tells it from any other.
public enum DocSummaryFile {
  /// "- 종류: 설계 문서 · 날짜: 2026-12-16 · 프로젝트: <label> · 자료 id: <id>".
  public static func metaLine(kind: DocMeta.Kind, date: String, project: String, id: String) -> String {
    "- 종류: \(kind.label) · 날짜: \(date) · 프로젝트: \(project)\(marker)\(id)"
  }

  static let marker = " · 자료 id: "

  /// A real calendar day as "YYYY-MM-DD" (it becomes part of a file name).
  public static func validDate(_ s: String) -> Bool {
    let u = Array(s.utf8)
    guard u.count == 10, u[4] == 0x2D, u[7] == 0x2D else { return false }
    for i in [0, 1, 2, 3, 5, 6, 8, 9] where !(0x30...0x39).contains(u[i]) { return false }
    guard let y = Int(jsSlice(s, 0, 4)), let m = Int(jsSlice(s, 5, 7)), let d = Int(jsSlice(s, 8, 10)), (1900...2999).contains(y), (1...12).contains(m) else {
      return false
    }
    let leap = (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
    return (1...[31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][m - 1]).contains(d)
  }

  /// The document a file names on its second line; nil for anything that is not a summary of ours (or not a regular file).
  public static func id(atPath p: String) -> String? {
    var st = Darwin.stat()
    guard lstat(p, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
    let fd = open(p, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var buf = [UInt8](repeating: 0, count: 4096)
    let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress!, 4096) }
    guard n > 0 else { return nil }
    let lines = jsSplit(String(decoding: buf[0..<n], as: UTF8.self), "\n")
    guard lines.count >= 2, jsStartsWith(lines[0], "# "), jsStartsWith(lines[1], "- 종류: ") else { return nil }
    let i = jsLastIndexOf(lines[1], marker)
    guard i >= 0 else { return nil }
    let id = jsSlice(lines[1], i + jsLength(marker))
    return DocsInbox.validID(id) ? id : nil
  }

  /// The summaries of document `id` under `root` (relative to it): `also` (meta.summaryFile) when it lies inside the root,
  /// then every <label>/docs/*.md that names it. Symlinked folders and files are never followed.
  public static func files(root: String, naming id: String, also: String? = nil) -> [String] {
    func isDir(_ p: String) -> Bool {
      var st = Darwin.stat()
      return lstat(p, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }
    func real(_ p: String) -> String? {
      guard let r = realpath(p, nil) else { return nil }
      defer { free(r) }
      return String(cString: r)
    }
    guard isDir(root), let realRoot = real(root) else { return [] }
    var out: [String] = []
    if let rel = also, !rel.isEmpty {
      // Inside the root as written and as resolved (no folder on the way may lead out of it).
      let p = JSPath.resolve([root, rel], cwd: "/")
      if jsStartsWith(p, root + "/"), let dir = real(JSPath.dirname(p)), dir == realRoot || jsStartsWith(dir, realRoot + "/"), Self.id(atPath: p) == id {
        out.append(JSPath.relative(root, p, cwd: "/"))
      }
    }
    for label in ((try? FS.readdir(root)) ?? []).sorted() where !jsStartsWith(label, ".") {
      let docs = JSPath.join(root, label, HubLayout.docsDir)
      guard isDir(JSPath.join(root, label)), isDir(docs) else { continue }
      for f in ((try? FS.readdir(docs)) ?? []).sorted() where jsEndsWith(f, ".md") && !jsStartsWith(f, ".") {
        let rel = JSPath.join(label, HubLayout.docsDir, f)
        if !out.contains(rel), Self.id(atPath: JSPath.join(docs, f)) == id { out.append(rel) }
      }
    }
    return out
  }
}
