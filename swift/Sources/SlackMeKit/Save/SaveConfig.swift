// app-save.ts saveConfig: a patch (changes by path) or a whole replacement, checked in TS's order: base sha, the pack's
// read-only paths, secrets, what changed, risky paths the owner has not confirmed, the bot's own loader (core schema,
// then the pack's check), the base sha again; then backup + atomic write keeping the file's mode.

import Darwin

extension Save {
  /// {"kind":"risky"}: the table a config save asks by (ConfigRisk with the pack's groups), for the app's hints. The
  /// decision stays with saveConfig: the app shows what needsConfirm names.
  static func riskyTable(_ ctx: Context) async throws -> JSObject {
    let info = try await packParts(ctx, configFile: ctx.paths.configFile).info
    let groups = ConfigRisk.groups(pack: info.riskyPaths).map { g -> JSONValue in ["group": .string(g.group), "paths": .array(g.paths.map { .string($0) })] }
    return ["ok": true, "groups": .array(groups)]
  }

  static func saveConfig(_ op: JSObject, _ ctx: Context) async throws -> JSObject {
    let file = ctx.paths.configFile
    let info = try await packParts(ctx, configFile: file).info
    let raw = try FS.readFile(file)
    let rawSha = sha(raw)
    if !matches(rawSha, op["baseSha"]) {
      return ["ok": false, "conflict": true, "currentSha": .string(rawSha), "error": "다른 곳에서 바뀜 · 다시 불러오기"]
    }
    let rawText = String(decoding: raw, as: UTF8.self)
    let before = try parseJSON(rawText)
    var after: JSONValue
    let text: String
    if op["mode"] == .string("patch") {
      after = try parseJSON(rawText)
      for c in try changes(op["changes"]) { try setPath(&after, c) }
      text = JSONWriter.stringify(after, indent: 2) + "\n"
    } else {
      let src = op["text"]
      do {
        after = try parseJSON(jsToString(src))  // JSON.parse(op.text) coerces with String()
      } catch {
        return ["ok": false, "error": .string("JSON 형식 오류: \(jsSlice(jsMessage(error), 0, 120))")]
      }
      guard case let .string(s)? = src else {
        throw JSThrown.type(src == .null ? "Cannot read properties of null (reading 'endsWith')" : "op.text.endsWith is not a function")
      }
      text = jsEndsWith(s, "\n") ? s : s + "\n"
    }
    for p in info.readOnlyPaths where !same(get(before, p), get(after, p)) {
      return ["ok": false, "error": .string("바꿀 수 없는 값: \(p.joined(separator: "."))")]
    }
    let secrets = Egress.knownSecrets(env: ctx.env, secretFileEnvs: info.secretFileEnvs, home: ctx.home)
    if let secret = Egress.problem(text, secrets: secrets, privateTerms: []) {
      return ["ok": false, "error": .string("설정에 비밀값으로 보이는 문자열 (\(secret)) · 비밀은 .env에")]
    }
    let changed = diffPaths(before, after, [])
    if changed.isEmpty { return ["ok": true, "sha": .string(rawSha), "changed": []] }
    let under = { (c: String, p: String) in jsStrictEquals(c, p) || jsStartsWith(c, "\(p).") }
    // What needs the owner's confirm, with its group: a change at or under a risky path, and a risky path inside a
    // block the change adds or drops whole (a review block written fresh with autoApprove on is asked, not slipped by).
    var asked: [(path: String, group: String)] = []
    func ask(_ path: String, _ group: String) {
      if !asked.contains(where: { jsStrictEquals($0.path, path) }) { asked.append((path, group)) }
    }
    for c in changed {
      for g in ConfigRisk.groups(pack: info.riskyPaths) {
        for p in g.paths {
          if under(c, p) {
            if !ConfigRisk.isSafe(c, after: get(after, jsSplit(c, "."))) { ask(c, g.group) }
          } else if under(p, c) {
            let (was, now) = (get(before, jsSplit(p, ".")), get(after, jsSplit(p, ".")))
            if !same(was, now) && !ConfigRisk.isSafe(p, after: now) { ask(p, g.group) }
          }
        }
      }
    }
    let seen = op["confirmedPaths"]
    var unconfirmed: [(path: String, group: String)] = []
    for c in asked {
      let confirmed: Bool
      switch seen {
      case nil, .null?: confirmed = false  // `op.confirmedPaths ?? []`
      case let .array(a)?: confirmed = a.contains { k in (k.stringValue.map { jsStrictEquals(c.path, $0) } ?? false) || jsStartsWith(c.path, "\(jsToString(k)).") }
      default: throw JSThrown.type("seen.some is not a function")
      }
      if !confirmed { unconfirmed.append(c) }
    }
    if !unconfirmed.isEmpty {
      var groups = JSObject()
      for c in unconfirmed { groups[c.path] = .string(c.group) }
      return ["ok": false, "needsConfirm": .array(unconfirmed.map { .string($0.path) }), "confirmGroups": .object(groups), "error": "확인이 필요한 항목"]
    }
    // The bot's own loader decides (zod defaults, enums, regexes, allowlist filtering), then the pack's check.
    let cfg: Config
    do {
      cfg = try ConfigLoader.parse(text: text)
    } catch {
      return ["ok": false, "error": .string(loaderText(error))]
    }
    if let pack = ctx.pack {
      let tmp = "\(file).app-save.\(ctx.pid).check.json"
      try FS.writeFile(tmp, text, mode: 0o600)
      defer { FS.rm(tmp) }
      if let problem = try await pack.describe(configFile: tmp).problem {
        return ["ok": false, "error": .string(problem.saveText)]
      }
    }
    let hub = hubCheck(changed, cfg, ctx)
    if case let .refuse(m)? = hub { return ["ok": false, "error": .string(m)] }
    var warnings: [JSONValue] = []
    let allow = Set(elements(get(after, ["trigger", "channels"])).map { JSKey(jsToString($0)) })
    for k in [["trigger", "questionChannels"], ["knowledge", "channels"]] {
      let dropped = elements(get(after, k)).filter { !allow.contains(JSKey(jsToString($0))) }
      if !dropped.isEmpty { warnings.append(.string("\(k.joined(separator: ".")): 허용 채널 밖이라 무시됨 \(dropped.count)개")) }
    }
    if case let .warn(m)? = hub { warnings.append(.string("hub.dir: \(m)")) }
    if !matches(sha(try FS.readFile(file)), op["baseSha"]) {
      return ["ok": false, "conflict": true, "currentSha": .string(sha(try FS.readFile(file))), "error": "저장 직전에 바뀜"]
    }
    try backup("config", raw, ctx)
    try writeAtomic(file, Array(text.utf8), mode: try FS.stat(file).mode & 0o777, ctx)
    return ["ok": true, "sha": .string(sha256Hex(text)), "changed": .array(changed.map { .string($0) }), "warnings": .array(warnings)]
  }

  /// The knowledge folder's location (private/knowledge-hub), checked with HubLayout.check against the NEW config (its
  /// folder and work projects) when a change touches `hub`: refused when not usable, a caution as a warning. Not checked
  /// (nil) when nothing under `hub` changed, or when the folder stays off at the same place, so turning it off always
  /// saves.
  static func hubCheck(_ changed: [String], _ cfg: Config, _ ctx: Context) -> HubLayout.Check? {
    let touched = changed.filter { jsStrictEquals($0, "hub") || jsStartsWith($0, "hub.") }
    if touched.isEmpty { return nil }
    let moved = touched.contains { jsStrictEquals($0, "hub") || jsStrictEquals($0, "hub.dir") }
    if !cfg.hub.enabled && !moved { return nil }
    return HubLayout.check(cfg.hub, home: ctx.home, dataRoot: ctx.paths.dataRoot, projectRoots: cfg.knowledge.chatDecisions?.projects ?? [])
  }

  /// The pack's parts (and its check of `configFile`), or none when no pack is installed.
  static func packParts(_ ctx: Context, configFile: String) async throws -> (info: PackDescription, problem: SaveConfigProblem?) {
    guard let pack = ctx.pack else { return (.none, nil) }
    do {
      return try await pack.describe(configFile: configFile)
    } catch {
      throw JSThrown.error("팩을 불러오지 못했어요: \(jsMessage(error))")
    }
  }

  /// A loader failure as app-save words it: zod issues "path: message" joined (first 400), else the message (first 200).
  static func loaderText(_ error: any Error) -> String {
    if let e = error as? ConfigError, let issues = e.issues {
      return jsSlice(issues.map { "\($0.pathString): \($0.message)" }.joined(separator: "; "), 0, 400)
    }
    return jsSlice(jsMessage(error), 0, 200)
  }

  /// `for (const c of op.changes)`: an array's elements; a string iterates its characters; anything else throws.
  static func changes(_ v: JSONValue?) throws -> [JSONValue] {
    switch v {
    case let .array(a)?: return a
    case let .string(s)?:
      // Each character `c` has no c.path: the first one fails exactly as TS does.
      if !s.isEmpty { throw JSThrown.type("Cannot read properties of undefined (reading 'length')") }
      return []
    default: throw JSThrown.type("op.changes is not iterable")
    }
  }

  /// `[...]` of what `get` found (undefined or a non-array: none).
  static func elements(_ v: JSONValue?) -> [JSONValue] { v?.arrayValue ?? [] }

  /// app-save `get(o, p)`: own properties and array elements; anything else (inherited, a primitive's) is undefined.
  static func get(_ v: JSONValue?, _ path: [String]) -> JSONValue? {
    var cur = v
    for k in path {
      switch cur {
      case let .object(o)?: cur = o[k]
      case let .array(a)?:
        if let i = arrayIndex(k) { cur = i < a.count ? a[i] : nil } else if k == "length" { cur = .number(Double(a.count)) } else { cur = nil }
      default: return nil
      }
    }
    return cur
  }

  /// Leaf paths that differ (arrays compared whole), keys in JS order: a's, then b's new ones.
  static func diffPaths(_ a: JSONValue?, _ b: JSONValue?, _ p: [String]) -> [String] {
    if case let .object(x)? = a, case let .object(y)? = b {
      var keys = x.keys
      for k in y.keys where !x.contains(k) { keys.append(k) }
      return keys.flatMap { diffPaths(x[$0], y[$0], p + [$0]) }
    }
    return same(a, b) ? [] : [p.joined(separator: ".")]
  }

  // MARK: - setPath, with JS property semantics

  /// app-save `setPath(after, c.path, c)`. Objects and arrays behave as in JS: an inherited name (toString, push…) or a
  /// primitive on the way is "경로가 객체가 아님", a missing key gets {}, an array index past the end leaves holes (null in
  /// JSON), a non-index name on an array is set where JSON.stringify never looks, `length` resizes. A change without a
  /// value sets undefined, which JSON.stringify leaves out (modelled as removing the key).
  static func setPath(_ root: inout JSONValue, _ c: JSONValue) throws {
    let p: JSONValue?
    switch c {
    case .null: throw JSThrown.type("Cannot read properties of null (reading 'path')")
    case let .object(o): p = o["path"]
    default: p = nil
    }
    let keys: [JSONValue]
    switch p {
    case nil: throw JSThrown.type("Cannot read properties of undefined (reading 'length')")
    case .null?: throw JSThrown.type("Cannot read properties of null (reading 'length')")
    case let .string(s)?: throw JSThrown.type(jsLength(s) == 0 ? "p.join is not a function" : "p.some is not a function")
    case .number?, .bool?: throw JSThrown.type("p.join is not a function")
    case let .object(o)?: throw JSThrown.type(jsTruthy(o["length"]) ? "p.some is not a function" : "p.join is not a function")
    case let .array(a)?: keys = a
    }
    let joined = joinPath(keys)
    let badKey = keys.contains { k in
      switch k {
      case .string, .number: return false
      default: return true
      }
    }
    let names = keys.map { k -> String in
      if case let .number(n) = k { return jsNumberToString(n) }
      return k.stringValue ?? ""
    }
    if keys.isEmpty || badKey || names.contains(where: { ["__proto__", "constructor", "prototype"].contains($0) }) {
      throw JSThrown.error("잘못된 경로: \(joined)")
    }
    let o = c.objectValue
    try assign(&root, names[...], delete: jsTruthy(o?["delete"]), value: o?["value"], path: joined)
  }

  private static func notObject(_ path: String) -> JSThrown { JSThrown.error("경로가 객체가 아님: \(path)") }

  private static func isContainer(_ v: JSONValue) -> Bool {
    switch v {
    case .object, .array: return true
    default: return false
    }
  }

  /// One step of the walk: `cur[k]` for every key but the last, then the assignment (or delete) on the last.
  private static func assign(_ cur: inout JSONValue, _ keys: ArraySlice<String>, delete del: Bool, value: JSONValue?, path: String) throws {
    let k = keys.first!
    let rest = keys.dropFirst()
    if rest.isEmpty { return try setLast(&cur, k, delete: del, value: value) }
    switch cur {
    case var .object(o):
      if let next = o[k] {
        guard isContainer(next) else { throw notObject(path) }
        var n = next
        try assign(&n, rest, delete: del, value: value, path: path)
        o[k] = n
      } else {
        if objectProtoNames.contains(k) || del { throw notObject(path) }  // an inherited function, or `!undefined`
        var n: JSONValue = .object(JSObject())
        try assign(&n, rest, delete: del, value: value, path: path)
        o[k] = n
      }
      cur = .object(o)
    case var .array(a):
      if let i = arrayIndex(k) {
        if i < a.count {
          guard isContainer(a[i]) else { throw notObject(path) }
          var n = a[i]
          try assign(&n, rest, delete: del, value: value, path: path)
          a[i] = n
        } else {
          if del { throw notObject(path) }
          guard i < maxArray else { throw JSThrown.range("Invalid string length") }
          var n: JSONValue = .object(JSObject())
          try assign(&n, rest, delete: del, value: value, path: path)
          while a.count < i { a.append(.null) }
          a.append(n)
        }
        cur = .array(a)
      } else if k == "length" || arrayProtoNames.contains(k) || objectProtoNames.contains(k) {
        throw notObject(path)  // a number or a function
      } else {
        // A named property on an array: created and written to, but never part of its JSON.
        if del { throw notObject(path) }
        var detached: JSONValue = .object(JSObject())
        try assign(&detached, rest, delete: del, value: value, path: path)
      }
    case .null:
      throw JSThrown.type("Cannot read properties of null (reading '\(k)')")
    case let .string(s):
      if arrayIndex(k).map({ $0 < jsLength(s) }) == true || k == "length" || stringProtoNames.contains(k) || objectProtoNames.contains(k) || del {
        throw notObject(path)
      }
      throw JSThrown.type("Cannot create property '\(k)' on string '\(s)'")
    case let .number(n):
      if ["toExponential", "toFixed", "toPrecision"].contains(k) || objectProtoNames.contains(k) || del { throw notObject(path) }
      throw JSThrown.type("Cannot create property '\(k)' on number '\(jsNumberToString(n))'")
    case let .bool(b):
      if objectProtoNames.contains(k) || del { throw notObject(path) }
      throw JSThrown.type("Cannot create property '\(k)' on boolean '\(b)'")
    }
  }

  private static func setLast(_ cur: inout JSONValue, _ k: String, delete del: Bool, value: JSONValue?) throws {
    switch cur {
    case var .object(o):
      // An existing key keeps its position, so the file keeps its order and layout.
      if del || value == nil { _ = o.removeValue(forKey: k) } else { o[k] = value! }
      cur = .object(o)
    case var .array(a):
      if let i = arrayIndex(k) {
        if del {
          if i < a.count { a[i] = .null }  // a hole
        } else {
          guard i < maxArray else { throw JSThrown.range("Invalid string length") }
          while a.count <= i { a.append(.null) }
          a[i] = value ?? .null
        }
      } else if k == "length" {
        if del { throw JSThrown.type("Cannot delete property 'length' of [object Array]") }
        let n = jsToNumber(value)
        guard n >= 0, n < 4_294_967_296, n.rounded(.towardZero) == n else { throw JSThrown.range("Invalid array length") }
        let len = Int(n)
        guard len < maxArray else { throw JSThrown.range("Invalid string length") }
        if len < a.count { a.removeLast(a.count - len) } else { while a.count < len { a.append(.null) } }
      }
      cur = .array(a)
    case .null:
      throw JSThrown.type(del ? "Cannot convert undefined or null to object" : "Cannot set properties of null (setting '\(k)')")
    case let .string(s):
      if del {
        if arrayIndex(k).map({ $0 < jsLength(s) }) == true || k == "length" {
          throw JSThrown.type("Cannot delete property '\(k)' of [object String]")
        }
        return
      }
      throw JSThrown.type("Cannot create property '\(k)' on string '\(s)'")
    case let .number(n):
      if del { return }
      throw JSThrown.type("Cannot create property '\(k)' on number '\(jsNumberToString(n))'")
    case let .bool(b):
      if del { return }
      throw JSThrown.type("Cannot create property '\(k)' on boolean '\(b)'")
    }
  }
}
