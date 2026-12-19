// app-save in Swift (SlackMeKit/Save, slackme-save): the TS tests of test/app-save-init.test.ts, the pack's part of a
// save (LocalPack's, from the config's mcpServers), and the Swift-only rules. Scratch data roots only.
import Foundation
import SlackMePack
import SlackMeTesting
import Testing

/// A shared install's world: a data root with spaces in its path that does not exist yet (the setup screen makes it),
/// its own state dir (no test override, as the TS test deletes SLACKME_TEST_STATE_DIR), code from the checkout.
struct SaveWorld {
  let base: String
  let data: String
  let home: String
  let codeRoot: String

  init(codeRoot: String = TestRepo.root) throws {
    base = try TempDataRoot.makeTempDir("acs init ")
    data = JSPath.join(base, "Application Support", "SlackMe")
    home = JSPath.join(base, "home")
    try FS.mkdirp(home)
    self.codeRoot = codeRoot
  }

  var paths: Paths { Paths(codeRoot: codeRoot, dataRoot: data) }
  var config: String { JSPath.join(data, "config", "slackme.json") }
  func file(_ rel: String) -> String { JSPath.join(data, rel) }
  func mode(_ rel: String) -> String { String(try! FS.stat(file(rel)).mode & 0o777, radix: 8) }
  func text(_ rel: String) throws -> String { try FS.readText(file(rel)) }

  /// The process environment app-save would see (the .env is loaded on top, as config.ts does).
  func context(pack: (any SavePackSource)? = nil, extra: [String: String] = [:], clock: any Clock = SystemClock()) -> Save.Context {
    var base = ["PATH": "/usr/bin:/bin", "HOME": home, "SLACKME_DATA_ROOT": data]
    for (k, v) in extra { base[k] = v }
    return Save.Context(
      paths: paths, env: BotEnv.load(paths: paths, base: base), home: home, clock: clock, pack: pack,
      guardBinary: JSPath.join(base["HOME"]!, "no-such-guard"))
  }

  /// One request, as the app sends it: the reply line parsed, and the raw line.
  func save(_ op: JSONValue, pack: (any SavePackSource)? = nil, extra: [String: String] = [:]) async -> (JSObject, String) {
    await save(raw: Array(JSONWriter.stringify(op).utf8), pack: pack, extra: extra)
  }

  func save(raw: [UInt8], pack: (any SavePackSource)? = nil, extra: [String: String] = [:]) async -> (JSObject, String) {
    let line = await Save.handle(raw, context(pack: pack, extra: extra))
    return ((try? JSONParser.parse(line))?.objectValue ?? JSObject(), line)
  }

  func remove() { FS.rm(base, recursive: true) }

  /// The TS test's first-run request.
  static let initOp: JSONValue = [
    "kind": "init", "principal": ["name": "민준", "role": "백엔드 엔지니어", "pronoun": "they"], "slackUserId": "U0FAKEUSER1",
    "channels": [["id": "C0FAKECHAN1", "name": "#dev"]], "repos": ["https://github.com/example-org/example-repo"], "postMode": "shadow",
    "workspaceUrl": "https://example.slack.com/",
  ]
}

/// Token-shaped values are built at run time, so no secret scanner mistakes this file for a leak.
let fakeToken = "\(["sk", "ant", "oat01"].joined(separator: "-"))-FAKEFAKEFAKEFAKEFAKEFAKE_test"

private func sha(_ f: String) throws -> String { sha256Hex(bytes: try FS.readFile(f)) }
private func strings(_ v: JSONValue?) -> [String] { (v?.arrayValue ?? []).compactMap(\.stringValue) }

@Suite("app-save in Swift")
struct SaveTests {
  // TS: test/app-save-init.test.ts "app-save init: a new install from templates, private permissions, config last"
  @Test("app-save init: a new install from templates, private permissions, config last")
  func initInstall() async throws {
    let w = try SaveWorld()
    defer { w.remove() }
    let (r, _) = await w.save(SaveWorld.initOp)
    #expect(r["ok"] == true, "\(r)")
    #expect(strings(r["changed"]).contains("config/slackme.json"))
    for f in ["config/slackme.json", ".env", "workspace/AGENTS.md", "profile/owner-preferences.md"] { #expect(FS.exists(w.file(f)), "\(f)") }
    #expect(w.mode(".env") == "600")
    #expect(w.mode("config/slackme.json") == "600")
    #expect(w.mode("state") == "700")
    #expect(w.mode(".claude-home") == "700")
    let cfg = try JSONParser.parse(try w.text("config/slackme.json"))
    #expect(cfg["principal"]?["name"] == "민준")
    #expect(cfg["trigger"]?["postMode"] == "shadow")
    #expect(cfg["trigger"]?["markPosts"] == true)
    #expect(cfg["review"]?["enabled"] == false)
    #expect(cfg["repos"] == [["name": "example-repo", "slug": "example-org/example-repo", "branch": "main"]])
    #expect(cfg["trigger"]?["channels"] == ["C0FAKECHAN1"])
    #expect(cfg["knowledge"]?["channels"] == ["C0FAKECHAN1"])
    #expect(cfg["slack"]?["workspaceUrl"] == "https://example.slack.com")
    let env = try w.text(".env")
    #expect(JSRegex("^APPROVER_USER_ID=U0FAKEUSER1$", "m").test(env))
    #expect(JSRegex(#"^APPROVER_NAME="?민준"?$"#, "m").test(env))
    // The template carries nobody's data: only what the setup screen sent ends up in the config.
    let text = try w.text("config/slackme.json")
    for m in JSRegex(#"\b[UCGDT]0[A-Z0-9]{6,}\b"#, "g").allMatches(in: text) { #expect(["U0FAKEUSER1", "C0FAKECHAN1"].contains(m.value), "\(m.value)") }
    let again = await w.save(["kind": "init", "principal": ["name": "x"], "slackUserId": "U0FAKEUSER1"]).0
    #expect(again["ok"] == false, "never overwrites a config")
  }

  // TS: test/app-save-init.test.ts "app-save secret: token into .env 0600, never echoed; bad keys and shapes refused"
  @Test("app-save secret: token into .env 0600, never echoed; bad keys and shapes refused")
  func secret() async throws {
    let w = try SaveWorld()
    defer { w.remove() }
    _ = await w.save(SaveWorld.initOp)
    let (r, raw) = await w.save(["kind": "secret", "key": "CLAUDE_CODE_OAUTH_TOKEN", "value": .string(fakeToken)])
    #expect(r["ok"] == true, "\(r)")
    #expect(r["changed"] == ["CLAUDE_CODE_OAUTH_TOKEN"])
    #expect(!raw.contains(fakeToken), "the value never comes back")
    #expect(JSRegex("^CLAUDE_CODE_OAUTH_TOKEN=\(fakeToken)$", "m").test(try w.text(".env")))
    #expect(JSRegex("^APPROVER_USER_ID=U0FAKEUSER1$", "m").test(try w.text(".env")), "other keys kept")
    #expect(w.mode(".env") == "600")
    let (bad, badRaw) = await w.save(["kind": "secret", "key": "CLAUDE_CODE_OAUTH_TOKEN", "value": "short\nINJECT=1"])
    #expect(bad["ok"] == false)
    #expect(!badRaw.contains("INJECT"))
    #expect(await w.save(["kind": "secret", "key": "OTHER_KEY_FILE", "value": "/tmp/key-file-path-xx"]).0["ok"] == false)
  }

  // TS: test/app-save-init.test.ts "a new install renders its own persona and its guards pass the self-check"
  // (the persona half: the guard self-check is SlackMeGuards', which this test target does not link; agent B tests it)
  @Test("a new install renders its own persona and its guards pass the self-check")
  func persona() async throws {
    let w = try SaveWorld()
    defer { w.remove() }
    _ = await w.save(SaveWorld.initOp)
    let cfg = try ConfigLoader.load(file: w.config)
    let s = try PersonaContext(cfg: cfg, env: w.context().env).render(PromptTemplates.answerSystem)
    #expect(s.hasPrefix("You are 민준 — 백엔드 엔지니어 — replying in Slack"), "\(jsSlice(s, 0, 60))")
    #expect(!s.contains("Optionally, after the reply"), "review off, no pack actions configured")
    #expect(!s.contains("{{"))
  }

  // TS: test/app-save-init.test.ts "app-save config: risky paths need a confirmation; blocks the core does not know are kept"
  @Test("app-save config: risky paths need a confirmation; blocks the core does not know are kept")
  func risky() async throws {
    let w = try SaveWorld()
    defer { w.remove() }
    _ = await w.save(SaveWorld.initOp)
    var cfg = try JSONParser.parse(try w.text("config/slackme.json")).objectValue!
    cfg["zzFakePack"] = ["anything": [1, 2], "nested": ["kept": true]]
    try FS.writeFile(w.config, JSONWriter.stringify(.object(cfg), indent: 2) + "\n")
    let patch: JSONValue = [["path": ["review", "repos"], "value": ["example-org/*"]]]
    let unconfirmed = await w.save(["kind": "config", "mode": "patch", "baseSha": .string(try sha(w.config)), "changes": patch]).0
    #expect(unconfirmed["needsConfirm"] == ["review.repos"])
    let ok = await w.save(["kind": "config", "mode": "patch", "baseSha": .string(try sha(w.config)), "changes": patch, "confirmedPaths": ["review.repos"]]).0
    #expect(ok["ok"] == true, "\(ok)")
    let after = try JSONParser.parse(try w.text("config/slackme.json"))
    #expect(after["review"]?["repos"] == ["example-org/*"])
    #expect(after["zzFakePack"] == ["anything": [1, 2], "nested": ["kept": true]])
    let plain = await w.save(["kind": "config", "mode": "patch", "baseSha": .string(try sha(w.config)), "changes": [["path": ["answer", "timeoutSec"], "value": 400]]]).0
    #expect(plain["ok"] == true, "an ordinary setting needs no confirmation")
    let stale = await w.save(["kind": "config", "mode": "patch", "baseSha": "stale", "changes": [["path": ["answer", "timeoutSec"], "value": 401]]]).0
    #expect(stale["ok"] == false, "a stale base never writes")
  }

  // TS: test/app-save-init.test.ts "app-save: duplicate .env keys collapse to one; a malformed request never echoes its input"
  @Test("app-save: duplicate .env keys collapse to one; a malformed request never echoes its input")
  func duplicates() async throws {
    let w = try SaveWorld()
    defer { w.remove() }
    _ = await w.save(SaveWorld.initOp)
    try FS.appendFile(w.file(".env"), "CLAUDE_CODE_OAUTH_TOKEN=old-value-one-xxxxxxxxxxxxxxxx\nCLAUDE_CODE_OAUTH_TOKEN=old-value-two-xxxxxxxxxxxxxxxx\n")
    #expect(await w.save(["kind": "secret", "key": "CLAUDE_CODE_OAUTH_TOKEN", "value": .string(fakeToken)]).0["ok"] == true)
    let lines = jsSplit(try w.text(".env"), "\n").filter { $0.hasPrefix("CLAUDE_CODE_OAUTH_TOKEN=") }
    #expect(lines == ["CLAUDE_CODE_OAUTH_TOKEN=\(fakeToken)"])
    let (r, raw) = await w.save(raw: Array(#"{"kind":"secret","value":"\#(fakeToken)"#.utf8))
    #expect(!raw.contains("FAKEFAKE"), "parse errors never quote the input")
    #expect(r["error"] == "요청을 읽지 못했어요")
  }

  @Test("save: the Swift-only blocks are risky too (backends ·실행·, sessionMemory ·비공개 자료·)")
  func swiftOnlyRisky() async throws {
    let w = try SaveWorld()
    defer { w.remove() }
    _ = await w.save(SaveWorld.initOp)
    let r = await w.save([
      "kind": "config", "mode": "patch", "baseSha": .string(try sha(w.config)),
      "changes": [["path": ["sessionMemory", "enabled"], "value": true], ["path": ["backends", "slack"], "value": "webapi"]],
    ]).0
    // A block the patch creates differs as a whole (TS diffPaths compares it with undefined): its top path.
    #expect(r["needsConfirm"] == ["sessionMemory", "backends"], "\(r)")
    #expect(r["confirmGroups"] == ["sessionMemory": "비공개 자료", "backends": "실행"], "each path says its group: \(r)")
    let bad = await w.save([
      "kind": "config", "mode": "patch", "baseSha": .string(try sha(w.config)), "confirmedPaths": ["sessionMemory"],
      "changes": [["path": ["sessionMemory", "retention"], "value": "shred"]],
    ]).0
    #expect(bad["ok"] == false && bad["error"]?.stringValue?.hasPrefix("sessionMemory.retention: ") == true, "validated strictly: \(bad)")
  }

  @Test("risky: the table a config save asks by, for the app's hints (the core groups in order)")
  func riskyTable() async throws {
    let w = try SaveWorld()
    defer { w.remove() }
    let r = await w.save(["kind": "risky"]).0
    #expect(r["ok"] == true, "\(r)")
    #expect(r["groups"]?.arrayValue?.compactMap { $0["group"]?.stringValue } == ConfigRisk.core.map(\.group))
    #expect(r["groups"]?.arrayValue?.first?["paths"] == .strings(ConfigRisk.core[0].paths))
  }

  @Test("save: one saver at a time (a fresh lock is busy, a stale one is taken over); an unchanged config is not written")
  func lockAndNoChange() async throws {
    let w = try SaveWorld()
    defer { w.remove() }
    _ = await w.save(SaveWorld.initOp)
    let lock = JSPath.join(w.data, "state", "edits", ".lock")
    try FS.writeFile(lock, "")
    let busy = await w.save(["kind": "config", "mode": "patch", "baseSha": .string(try sha(w.config)), "changes": []]).0
    #expect(busy == ["ok": false, "error": "다른 저장이 진행 중"])
    let old = timespec(tv_sec: time(nil) - 120, tv_nsec: 0)
    var times = [old, old]
    _ = utimensat(AT_FDCWD, lock, &times, 0)  // two minutes old: stale
    let r = await w.save(["kind": "config", "mode": "patch", "baseSha": .string(try sha(w.config)), "changes": []]).0
    #expect(r["ok"] == true && r["changed"] == [], "\(r)")
    #expect(!FS.exists(lock), "the lock goes with the save")
    #expect(try FS.readdir(JSPath.join(w.data, "state", "edits")).filter { $0.hasSuffix(".bak") }.isEmpty, "nothing written, nothing backed up")
  }
}

@Suite("app-save with mcpServers")
struct SavePackTests {
  @Test("mcpServers is risky (실행) with or without a pack; a secretEnv file's content is a known secret; a bad block is the loader's error")
  func packParts() async throws {
    let w = try SaveWorld()
    defer { w.remove() }
    _ = await w.save(SaveWorld.initOp)
    func patch(_ path: [JSONValue], _ v: JSONValue, confirmed: [JSONValue] = [], extra: [String: String] = [:]) async throws -> JSObject {
      let pack = LocalPackSaveSource.forInstall(paths: w.paths, home: w.home, env: BotEnv([:]))
      return await w.save(
        ["kind": "config", "mode": "patch", "baseSha": .string(try sha(w.config)), "changes": [["path": .array(path), "value": v]], "confirmedPaths": .array(confirmed)],
        pack: pack, extra: extra
      ).0
    }
    let server: JSONValue = ["command": "~/bin/fake-mcp-tx", "secretEnv": ["FAKE_SIGNER_KEY_FILE"], "approvalTools": ["send_tx"]]
    // The first server: risky before any pack exists (the core's own 실행 group).
    #expect(try await patch(["mcpServers"], ["fake-tx": server])["needsConfirm"] == ["mcpServers"])
    #expect(try await patch(["mcpServers"], ["fake-tx": server], confirmed: ["mcpServers"])["ok"] == true)
    #expect(try await patch(["mcpServers", "fake-tx", "timeoutSec"], 120)["needsConfirm"] == ["mcpServers.fake-tx.timeoutSec"])
    // Switching a tool to run without the ✅ asks too (실행), and the loader refuses one with no preflight.
    let auto = try await patch(["mcpServers", "fake-tx", "autoExecute"], ["send_tx"])
    #expect(auto["needsConfirm"] == ["mcpServers.fake-tx.autoExecute"] && auto["confirmGroups"] == ["mcpServers.fake-tx.autoExecute": "실행"], "\(auto)")
    #expect(try await patch(["mcpServers", "fake-tx", "autoExecute"], ["send_tx"], confirmed: ["mcpServers"]) == [
      "ok": false, "error": #"mcpServers.fake-tx.autoExecute.0: "send_tx" has no preflight: a tool runs without the ✅ only after its check passes"#,
    ])
    #expect(try await patch(["mcpServers", "fake-tx", "timeoutSec"], 0, confirmed: ["mcpServers"]) == [
      "ok": false, "error": "mcpServers.fake-tx.timeoutSec: Too small: expected number to be >0",
    ], "the loader's issue")
    #expect(try await patch(["mcpServers", "fake-tx", "tools"], ["send_tx"], confirmed: ["mcpServers"]) == [
      "ok": false,
      "error": #"mcpServers.fake-tx.approvalTools.0: "send_tx" is also in tools: a tool is either read-only (tools) or approved first (approvalTools); mcpServers.fake-tx.secretEnv: Invalid secretEnv: a server with tools is started by claude from its MCP config, so it gets no secrets (put the secret tools on a server of their own)"#,
    ])

    // A secret the server names by file: never saved into the config or a doc.
    let keyFile = JSPath.join(w.base, "fake.key")
    let secret = "0xFAKE00112233445566778899aabbccddeeff"
    try FS.writeFile(keyFile, secret + "\n")
    let r = try await patch(["principal", "role"], .string(secret), extra: ["FAKE_SIGNER_KEY_FILE": keyFile])
    #expect(r == ["ok": false, "error": "설정에 비밀값으로 보이는 문자열 (known-secret) · 비밀은 .env에"])
    let agents = JSPath.join(w.data, "workspace", "AGENTS.md")
    let pack = LocalPackSaveSource.forInstall(paths: w.paths, home: w.home, env: BotEnv([:]))
    let d = await w.save(["kind": "doc", "file": "agents", "baseSha": .string(try sha(agents)), "text": .string("note \(secret)\n")], pack: pack, extra: ["FAKE_SIGNER_KEY_FILE": keyFile]).0
    #expect(d == ["ok": false, "error": "저장 안 함 · 비밀값으로 보이는 문자열 (known-secret)"])
    let fine = await w.save(["kind": "doc", "file": "agents", "baseSha": .string(try sha(agents)), "text": "note\n"], pack: pack, extra: ["FAKE_SIGNER_KEY_FILE": keyFile]).0
    #expect(fine["ok"] == true, "\(fine)")
  }
}

/// The built `slackme-save` (skipped when this build has none): stdin → one line, exit 0, run the way the app runs it.
@Suite("slackme-save binary")
struct SaveBinaryTests {
  /// The slackme-save this build made (next to the test bundle: .build/debug, or the --scratch-path's).
  static let binary = TestProducts.executable("slackme-save")

  @Test("slackme-save: one request in, one line out, exit 0; mcpServers in the config is risky, natively (no server started)", .enabled(if: binary != nil))
  func binaryRun() async throws {
    let binary = try #require(Self.binary)
    let w = try SaveWorld()
    defer { w.remove() }
    let env = ["PATH": "/usr/bin:/bin", "HOME": w.home, "SLACKME_DATA_ROOT": w.data, "SLACKME_CODE_ROOT": TestRepo.root]
    func run(_ op: JSONValue) async throws -> (JSObject, ProcessResult) {
      let r = try await ProcessRunner.run(ProcessSpec(binary, [], environment: env, input: JSONWriter.stringify(op), timeout: .seconds(60)))
      return ((try? JSONParser.parse(jsTrim(r.stdoutText)))?.objectValue ?? JSObject(), r)
    }
    let (ok, p) = try await run(SaveWorld.initOp)
    #expect(p.exitCode == 0 && ok["ok"] == true, "\(p.stdoutText) \(p.stderrText)")
    #expect(p.stdoutText.hasSuffix("}\n") && !p.stdoutText.dropLast().contains("\n"), "one line")
    var cfg = try JSONParser.parse(try w.text("config/slackme.json")).objectValue!
    cfg["mcpServers"] = ["fake-chain": ["command": "~/bin/fake-mcp-chain", "tools": ["chain_info"]]]
    try FS.writeFile(w.config, JSONWriter.stringify(.object(cfg), indent: 2) + "\n")
    let (risky, _) = try await run([
      "kind": "config", "mode": "patch", "baseSha": .string(try sha(w.config)), "changes": [["path": ["mcpServers", "fake-chain", "tools"], "value": ["chain_info", "get_balance"]]],
    ])
    #expect(risky["needsConfirm"] == ["mcpServers.fake-chain.tools"], "\(risky)")
    let (unknown, p2) = try await run(["kind": "nope"])
    #expect(unknown == ["ok": false, "error": "알 수 없는 요청"] && p2.exitCode == 0)
  }
}
