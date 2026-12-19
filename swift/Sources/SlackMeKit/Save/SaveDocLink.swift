// Agent L (private/knowledge-hub/PLAN.md §9, §10): the save tool's doc-import-link op, and the link rules every part
// uses (this op, the digest's fetch, `slackme-bot docs fetch`). Notion and Confluence links only.
//   {"kind":"doc-import-link","url":"https://…","docKind":"design|meeting|other","project":"<label>|_team","date"?:"YYYY-MM-DD",
//    "title"?}  → {"ok":true,"id","meta":{…}} | {"ok":false,"error"}
// Under the save lock (Save.handle), like doc-import: the link (DocLink.check), the title (optional: NFC, one line, 200
// at most), the kind, the date and the project (a work project that exists here, or _team) are checked, then the link
// and the title for a secret (the reply names the category, never the value; no reply ever echoes the link). Writes
// only state/docs/<id>/meta.json (0600 in a 0700 folder, built in a hidden folder beside it and renamed into place):
// status pending, sourceURL = the link as checked, sourceName = its host, chars 0, title = the given one or the host.
// No text.md: the digest fetches the page first (SlackMeKnowledge/Docs/LinkFetch.swift), then files it like any import.
import Darwin
import Foundation

extension Save {
  static func importLink(_ op: JSObject, _ ctx: Context) async throws -> JSObject {
    func refuse(_ e: String) -> JSObject { ["ok": false, "error": .string(e)] }
    guard case let .string(raw)? = op["url"] else { return refuse(DocLink.Refusal.empty) }
    let link: DocLink.Target
    switch DocLink.check(raw) {
    case let .refuse(why): return refuse(why)
    case let .ok(t): link = t
    }
    let titleRule = "제목은 한 줄, \(DocImport.maxTitle)자 안으로 적어 주세요"
    var title: String
    switch op["title"] {
    case nil, .null?: title = ""
    case let .string(t)?: title = jsTrim(t.precomposedStringWithCanonicalMapping)  // NFC, as doc-import (PLAN §10 M3)
    default: return refuse(titleRule)
    }
    if jsLength(title) > DocImport.maxTitle || !DocImport.oneLine(title) { return refuse(titleRule) }
    if title.isEmpty { title = link.host }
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
    let cfg: Config
    do { cfg = try ConfigLoader.load(file: ctx.paths.configFile) } catch { return refuse("설정을 읽지 못했어요 · 설정을 먼저 고쳐 주세요") }
    let project = jsTrim(op["project"]?.stringValue ?? "")
    let labels = HubProjects.list(cfg, home: ctx.home).map(\.label) + [HubLayout.teamLabel]
    guard labels.contains(where: { jsStrictEquals($0, project) }) else { return refuse("작업 프로젝트를 골라 주세요 (목록에 없는 프로젝트예요)") }
    // The link ends up in meta.json, in the fetch run's prompt and (when it passes again) in the summary: no secret.
    let parts = try await packParts(ctx, configFile: ctx.paths.configFile)
    let secrets = Egress.knownSecrets(env: ctx.env, secretFileEnvs: parts.info.secretFileEnvs, home: ctx.home)
    for v in [link.url, title] {
      if let p = Egress.problem(v, secrets: secrets, privateTerms: []) { return refuse("저장 안 함 · 비밀값으로 보이는 문자열 (\(p)) · 빼고 다시 넣어 주세요") }
    }

    let now = ctx.clock.nowMs()
    let inbox = DocsInbox.dir(stateDir: ctx.paths.stateDir)
    do {
      try DocImport.privateDir(inbox)
      // What an import that crashed left behind: gone after ten minutes (as doc-import does).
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
      var meta = DocMeta(
        id: id, title: title, kind: kind, project: project, date: date, addedAt: Double(now), sourceName: link.host, sourceExt: nil, chars: 0)
      meta.sourceURL = link.url
      let tmp = JSPath.join(inbox, ".import-\(id)-\(ctx.pid)")
      FS.rm(tmp, recursive: true)
      defer { FS.rm(tmp, recursive: true) }
      try DocImport.privateDir(tmp)
      try writeAtomic(JSPath.join(tmp, DocsInbox.meta), Array((JSONWriter.stringify(meta.json, indent: 2) + "\n").utf8), mode: 0o600, ctx)
      try FS.rename(tmp, DocsInbox.docDir(stateDir: ctx.paths.stateDir, id: id))
      return ["ok": true, "id": .string(id), "meta": meta.json]
    } catch {
      // Never the error's own text: it names paths, and the reply goes to the app as is.
      return refuse("자료를 저장하지 못했어요 · 디스크 공간과 권한을 확인해 주세요")
    }
  }
}

/// A link import's rules (PLAN §9, §10: Notion and Confluence only). One check for the save op, the digest (on the
/// stored link, before every fetch) and `docs fetch`. Strict on purpose: the link goes into a model's prompt and a
/// tool's arguments, and the host into the Confluence tool's cloudId, so the host is only ever a lower-case DNS name of
/// letters, digits, '-' and '.', and the rest printable ASCII.
public enum DocLink {
  /// UTF-16 units, the link as given and as stored (the Confluence tool takes 2048 at most).
  public static let maxURL = 2048
  /// The title rule doc-import uses: one line, at most this many UTF-16 units.
  public static let maxTitle = DocImport.maxTitle

  /// Where a page comes from, which decides the one tool its fetch run may call.
  public enum Source: String, Sendable, CaseIterable {
    /// notion.so, *.notion.so, *.notion.site
    case notion
    /// *.atlassian.net with a /wiki/ path
    case confluence

    /// The source in a reason for the app ("Notion 페이지를 …").
    public var label: String {
      switch self {
      case .notion: "Notion"
      case .confluence: "Confluence"
      }
    }
  }

  /// A link that passed: as fetched and stored.
  public struct Target: Sendable, Equatable {
    /// "https://" + host + the rest as given, printable ASCII only (other characters percent-encoded), ":443" dropped.
    public var url: String
    /// The lower-case DNS name.
    public var host: String
    public var source: Source

    public init(url: String, host: String, source: Source) {
      self.url = url
      self.host = host
      self.source = source
    }
  }

  public enum Verdict: Sendable, Equatable {
    case ok(Target)
    /// Why, in words for the app (never the link itself).
    case refuse(String)
  }

  /// The refusals' words.
  public enum Refusal {
    public static let empty = "링크를 넣어 주세요"
    public static let tooLong = "링크가 너무 길어요 (최대 \(maxURL)자)"
    public static let malformed = "링크 형식이 아니에요"
    public static let notHTTPS = "https:// 로 시작하는 링크만 넣을 수 있어요"
    public static let userinfo = "아이디나 비밀번호가 들어간 링크는 넣을 수 없어요"
    public static let ipLiteral = "IP 주소로 된 링크는 넣을 수 없어요"
    public static let privateName = "내부 주소(localhost · .local · 점 없는 이름 등)는 넣을 수 없어요"
    public static let port = "443 이외의 포트는 쓸 수 없어요"
    public static let google = "Google Drive 커넥터를 claude.ai에서 연결해야 해요"
    public static let unsupported = "지금은 Notion·Confluence 링크만 가져올 수 있어요"
    /// A query or fragment parameter that usually carries a credential (`name` is one of DocLink.secretParams).
    public static func secretParam(_ name: String) -> String { "링크에 토큰이나 키로 보이는 값이 있어요 (\(name)) · 빼고 다시 넣어 주세요" }
  }

  /// Last labels of names that only resolve inside a network (or never).
  static let privateTLDs: Set<String> = [
    "localhost", "local", "localdomain", "internal", "intranet", "lan", "home", "corp", "private", "arpa", "test", "invalid", "example",
  ]

  /// Query / fragment parameter names that carry credentials (compared lower-cased, percent-decoded). Not "key": legacy
  /// Confluence links name a space with it (…/viewspace.action?key=SPACE).
  public static let secretParams: Set<String> = [
    "token", "access_token", "id_token", "refresh_token", "auth", "auth_token", "authorization", "api_key", "apikey", "secret",
    "client_secret", "password", "passwd", "pwd", "sig", "signature", "x-amz-signature", "x-amz-credential", "x-amz-security-token",
    "credential", "credentials", "jwt", "sessionid", "session_id",
  ]

  public static let googleHosts: Set<String> = ["docs.google.com", "drive.google.com"]

  /// The verdict on a link as the owner gave it (trimmed first).
  public static func check(_ raw: String) -> Verdict {
    let s = jsTrim(raw)
    if s.isEmpty { return .refuse(Refusal.empty) }
    if jsLength(s) > maxURL { return .refuse(Refusal.tooLong) }
    // No whitespace, control or invisible format character anywhere, and no backslash (browsers read it as "/").
    for u in s.unicodeScalars {
      let cat = u.properties.generalCategory
      if u.properties.isWhitespace || cat == .control || cat == .format || cat == .lineSeparator || cat == .paragraphSeparator || u == "\\" {
        return .refuse(Refusal.malformed)
      }
    }
    let lower = jsToLowerCase(s)
    guard jsStartsWith(lower, "https://") else {
      return .refuse(jsStartsWith(lower, "https:") ? Refusal.malformed : Refusal.notHTTPS)
    }
    let rest = jsSlice(s, 8)
    // The authority runs to the first "/", "?" or "#".
    var end = jsLength(rest)
    for c in ["/", "?", "#"] {
      let i = jsIndexOf(rest, c)
      if i >= 0 && i < end { end = i }
    }
    let authority = jsSlice(rest, 0, end)
    let tail = jsSlice(rest, end)
    if jsIncludes(authority, "@") { return .refuse(Refusal.userinfo) }
    if jsStartsWith(authority, "[") { return .refuse(Refusal.ipLiteral) }
    if authority.isEmpty || !authority.unicodeScalars.allSatisfy({ $0.isASCII }) { return .refuse(Refusal.malformed) }
    var host = jsToLowerCase(authority)
    let colon = jsLastIndexOf(host, ":")
    if colon >= 0 {
      if jsSlice(host, colon + 1) != "443" { return .refuse(Refusal.port) }
      host = jsSlice(host, 0, colon)
    }
    switch hostVerdict(host) {
    case let .some(why): return .refuse(why)
    case .none: break
    }
    if googleHosts.contains(host) { return .refuse(Refusal.google) }
    guard let source = source(host: host, path: path(of: tail)) else { return .refuse(Refusal.unsupported) }
    // The rest as given, with anything outside printable ASCII (and "<>^`{|} or a quote) percent-encoded.
    var encoded = ""
    for u in tail.unicodeScalars {
      if u.value >= 0x21 && u.value <= 0x7E && !"\"<>^`{|}".unicodeScalars.contains(u) {
        encoded.unicodeScalars.append(u)
      } else {
        for b in String(u).utf8 { encoded += "%" + jsToUpperCase(jsPadStart(String(b, radix: 16), 2, "0")) }
      }
    }
    let url = "https://" + host + encoded
    if jsLength(url) > maxURL { return .refuse(Refusal.tooLong) }
    if let name = secretParam(in: encoded) { return .refuse(Refusal.secretParam(name)) }
    return .ok(Target(url: url, host: host, source: source))
  }

  /// Why `host` (lower-cased, no port) cannot be fetched, or nil: dotted labels of letters, digits and '-' (1–63 each,
  /// not starting or ending with '-', 253 in all), at least two, no trailing dot; the last one starting with a letter
  /// (a number there is an IPv4 address in one of its many spellings: 127.1, 2130706433, 0x7f.1); no private name.
  static func hostVerdict(_ host: String) -> String? {
    guard !host.isEmpty, jsLength(host) <= 253 else { return Refusal.malformed }
    let labels = jsSplit(host, ".")
    for l in labels {
      let u = Array(l.utf8)
      guard !u.isEmpty, u.count <= 63, u.allSatisfy({ (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }), u.first != 0x2D, u.last != 0x2D
      else {
        // A trailing dot or an empty label is malformed; so is anything but letters, digits and '-'.
        return Refusal.malformed
      }
    }
    let last = labels[labels.count - 1]
    if let f = last.utf8.first, !(0x61...0x7A).contains(f) { return Refusal.ipLiteral }
    if labels.count < 2 { return Refusal.privateName }
    if privateTLDs.contains(last) { return Refusal.privateName }
    return nil
  }

  /// The first parameter of the query or the fragment whose name is in `secretParams`.
  static func secretParam(in tail: String) -> String? {
    var parts: [String] = []
    let hash = jsIndexOf(tail, "#")
    let beforeHash = hash >= 0 ? jsSlice(tail, 0, hash) : tail
    let q = jsIndexOf(beforeHash, "?")
    if q >= 0 { parts.append(jsSlice(beforeHash, q + 1)) }
    if hash >= 0 { parts.append(jsSlice(tail, hash + 1)) }
    for part in parts {
      for pair in jsSplit(part, "&") {
        let eq = jsIndexOf(pair, "=")
        let raw = eq >= 0 ? jsSlice(pair, 0, eq) : pair
        let name = jsToLowerCase(raw.removingPercentEncoding ?? raw)
        if secretParams.contains(name) { return name }
      }
    }
    return nil
  }

  /// The path of a link's rest: up to the first "?" or "#".
  static func path(of tail: String) -> String {
    var end = jsLength(tail)
    for c in ["?", "#"] {
      let i = jsIndexOf(tail, c)
      if i >= 0 && i < end { end = i }
    }
    return jsSlice(tail, 0, end)
  }

  /// Notion: notion.so, *.notion.so, *.notion.site; Confluence: *.atlassian.net under /wiki; nil for anything else.
  static func source(host: String, path: String) -> Source? {
    if host == "notion.so" || jsEndsWith(host, ".notion.so") || jsEndsWith(host, ".notion.site") { return .notion }
    if jsEndsWith(host, ".atlassian.net") && (path == "/wiki" || jsStartsWith(path, "/wiki/")) { return .confluence }
    return nil
  }
}
