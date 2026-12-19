// app-save.ts saveDoc: the editable docs by key. Everything else (reviews.md, owner-voice.md, owner-learned.md,
// owner-notes/, owner-profile/, owner-sessions.md) is generated and refused. Every editable doc ends up readable by the
// answering model, so the bot's own egress gate runs first (reason class only).

extension Save {
  static func saveDoc(_ op: JSObject, _ ctx: Context) async throws -> JSObject {
    let parts = try await packParts(ctx, configFile: ctx.paths.configFile)
    guard let t = try docTarget(op["file"], ctx, parts.problem) else {
      return ["ok": false, "error": .string("편집할 수 없는 파일: \(jsToString(op["file"]))")]
    }
    let exists = FS.exists(t.file)
    let raw: [UInt8] = exists ? try FS.readFile(t.file) : []
    if !matches(sha(raw), op["baseSha"]) {
      return ["ok": false, "conflict": true, "currentSha": .string(sha(raw)), "error": "다른 곳에서 바뀜 · 다시 불러오기"]
    }
    guard case let .string(text)? = op["text"] else {
      switch op["text"] {  // egressProblem(text, …) starts with text.toLowerCase()
      case nil: throw JSThrown.type("Cannot read properties of undefined (reading 'toLowerCase')")
      case .null?: throw JSThrown.type("Cannot read properties of null (reading 'toLowerCase')")
      default: throw JSThrown.type("text.toLowerCase is not a function")
      }
    }
    let secrets = Egress.knownSecrets(env: ctx.env, secretFileEnvs: parts.info.secretFileEnvs, home: ctx.home)
    if let problem = Egress.problem(text, secrets: secrets, privateTerms: Egress.privateTerms(env: ctx.env)) {
      return ["ok": false, "error": .string("저장 안 함 · \(problem == "private-term" ? "비공개 단어 포함" : "비밀값으로 보이는 문자열 (\(problem))")")]
    }
    if jsStrictEquals(String(decoding: raw, as: UTF8.self), text) { return ["ok": true, "sha": .string(sha(raw)), "changed": []] }
    if !matches(sha(exists ? try FS.readFile(t.file) : []), op["baseSha"]) {
      return ["ok": false, "conflict": true, "error": "저장 직전에 바뀜"]
    }
    let key = jsToString(op["file"])
    if exists {
      try backup(unsafeName.replace(key, with: "_"), raw, ctx)
    } else {
      try FS.mkdirp(JSPath.dirname(t.file))  // a doc a new install has not made yet
    }
    try writeAtomic(t.file, Array(text.utf8), mode: exists ? try FS.stat(t.file).mode & 0o777 : 0o644, ctx)
    return ["ok": true, "sha": .string(sha256Hex(text)), "changed": [.string(key)], "warnings": .array(t.warn.map { [.string($0)] } ?? [])]
  }

  private static let unsafeName = JSRegex("[^A-Za-z0-9._-]", "g")

  /// docTarget(key): the file a key names and the warning that goes with it; nil = not editable here.
  static func docTarget(_ key: JSONValue?, _ ctx: Context, _ packProblem: SaveConfigProblem?) throws -> (file: String, warn: String?)? {
    guard case let .string(k)? = key else {
      switch key {
      case nil: throw JSThrown.type("Cannot read properties of undefined (reading 'startsWith')")
      case .null?: throw JSThrown.type("Cannot read properties of null (reading 'startsWith')")
      default: throw JSThrown.type("key.startsWith is not a function")
      }
    }
    if k == "agents" { return (JSPath.join(ctx.paths.workspace, "AGENTS.md"), nil) }
    if k == "chat-decisions" { return (JSPath.join(ctx.paths.knowledgeDir, "owner-chat-decisions.md"), "봇이 30분마다 덧붙이는 파일") }
    if k == "decisions" { return (JSPath.join(ctx.paths.knowledgeDir, "decisions.md"), "채널 정리 중에 저장하면 덮어써질 수 있음") }
    if jsStartsWith(k, "profile:") {
      // The sources of knowledge/owner-profile/ (synced verbatim every 15 min): found by name in ownerProfileFiles,
      // read with the bot's own loader (the pack's check included, as TS's loadConfig ran it).
      let cfg = try ConfigLoader.load(file: ctx.paths.configFile)
      if let packProblem { throw JSThrown.error(packProblem.message) }
      let name = jsSlice(k, jsLength("profile:"))
      let files = (cfg.knowledge.ownerProfileFiles ?? []).map { expandHome($0, home: ctx.home) }
      return files.first { jsStrictEquals(JSPath.basename($0), name) }.map { ($0, nil) }
    }
    return nil
  }
}
