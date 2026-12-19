// Agent A: `doctor` detection — only a fixture HOME, stub CLIs and no system dirs, so the real claude/codex/agy are
// never found or run.
import Darwin
import Foundation
import SlackMeLLM
import SlackMeTesting
import Testing

private struct Home {
  let dir: String
  init() throws { dir = try TempDataRoot.makeTempDir("slackme-home-") }
  func path(_ parts: String...) -> String { JSPath.join([dir] + parts) }
  func remove() { FS.rm(dir, recursive: true) }
  /// A stub CLI living in <dir>/bin.
  func stub(_ dir: String, _ name: String, _ responses: [StubResponse]) throws -> StubCLI {
    let s = try StubCLI(root: dir)
    try s.install(name, responses: responses)
    return s
  }
  /// A plain file (no stub machinery).
  func file(_ path: String, _ text: String, mode: mode_t) throws {
    try FS.mkdirp(JSPath.dirname(path))
    try FS.writeFile(path, text)
    chmod(path, mode)
  }
}

@Suite("Detect (fixture HOME, stub CLIs)")
struct LLMDetectTests {
  @Test("doctor: claude in ~/.local/bin, codex from the newest nvm (numeric order), agy from review.agyBin → backends.json")
  func doctor() async throws {
    let root = try TempDataRoot()
    let home = try Home()
    defer {
      root.remove()
      home.remove()
    }
    let claude = try home.stub(
      home.path(".local"), "claude",
      [StubResponse(stdout: "2.1.347 (Claude Code)\n"), StubResponse(stdout: #"{"loggedIn":true,"authMethod":"claude.ai","email":"someone@example.com"}"# + "\n")])
    var codex: [String: StubCLI] = [:]
    for v in ["v9.0.0", "v10.1.0", "v24.13.0"] {
      codex[v] = try home.stub(home.path(".nvm", "versions", "node", v), "codex", [StubResponse(stdout: "codex-cli \(v)\n"), StubResponse(stdout: "Not logged in\n", exitCode: 1)])
    }
    let agy = try home.stub(home.path("tools"), "agy", [StubResponse(stdout: "1.5.31\n"), StubResponse(exitCode: 1)])
    var cfg = try root.config()
    cfg.review.agyBin = "~/tools/bin/agy"
    let env = BotEnv(["PATH": "/usr/bin:/bin", "HOME": home.dir, "CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat01-FAKE", "SLACK_BOT_TOKEN": "xoxb-FAKE"])
    let rows = try await Detect.doctor(config: cfg, paths: root.paths, env: env, home: home.dir, systemDirs: [], clock: FakeClock(1_700_000_000_000))

    #expect(rows.map(\.id) == [.claude, .codex, .agy])
    #expect(rows[0] == Detect.Found(id: .claude, state: .ok, path: home.path(".local", "bin", "claude"), source: "~/.local/bin", version: "2.1.347 (Claude Code)", login: .loggedIn, loginMethod: "claude.ai"))
    #expect(rows[1] == Detect.Found(id: .codex, state: .ok, path: home.path(".nvm", "versions", "node", "v24.13.0", "bin", "codex"), source: "nvm", version: "codex-cli v24.13.0", login: .loggedOut))
    #expect(rows[2] == Detect.Found(id: .agy, state: .ok, path: home.path("tools", "bin", "agy"), source: "config", version: "1.5.31", login: .loggedOut))
    #expect(codex["v9.0.0"]!.calls("codex").isEmpty && codex["v10.1.0"]!.calls("codex").isEmpty)

    let calls = claude.calls("claude")
    #expect(calls.map(\.arguments) == [["--version"], ["auth", "status", "--json"]])
    #expect(agy.calls("agy").map(\.arguments) == [["--version"], ["login", "--status"]])
    #expect(codex["v24.13.0"]!.calls("codex").map(\.arguments) == [["--version"], ["login", "status"]])
    for c in calls {
      #expect(jsStartsWith(c.environment["PATH"] ?? "", home.path(".local", "bin") + ":"), "the CLI's own dir first")
      #expect(c.environment["CLAUDE_CODE_OAUTH_TOKEN"] == nil && c.environment["SLACK_BOT_TOKEN"] == nil, "the connector env")
    }

    let file = root.paths.state("backends.json")
    #expect(try FS.stat(file).mode == 0o600)
    let j = try JSONParser.parse(FS.readText(file))
    #expect(j["v"] == 1 && j["checkedAt"] == "2023-11-14T22:13:20.000Z")
    #expect(
      j["claude"]
        == [
          "state": "ok", "path": .string(home.path(".local", "bin", "claude")), "source": "~/.local/bin", "version": "2.1.347 (Claude Code)", "problem": nil,
          "login": "logged_in", "loginMethod": "claude.ai", "use": "main", "roles": ["answer", "router", "scope", "text", "reviewB", "reviewVerify"],
          "sandboxAuth": "oauthToken",
        ])
    #expect(j["codex"]?["use"] == "detect-only" && j["codex"]?["roles"] == [] && j["codex"]?["sandboxAuth"] == nil)
    #expect(j["agy"]?["use"] == "review-a" && j["agy"]?["roles"] == ["reviewA"] && j["agy"]?["login"] == "logged_out")
    #expect(!(try FS.readText(file)).contains("someone@"), "nothing the login check prints is kept")
    #expect(
      Detect.summary(rows[0], config: cfg, env: env)
        == "claude  ok  2.1.347 (Claude Code)  \(home.path(".local", "bin", "claude")) (~/.local/bin)  로그인: logged_in (claude.ai)  봇 실행 인증: oauthToken  main: answer, router, scope, text, reviewB, reviewVerify")
    #expect(Detect.summary(Detect.Found(id: .codex, state: .missing), config: cfg, env: env) == "codex  missing  detect-only")
  }

  @Test("missing, not executable, an #!/usr/bin/env interpreter that is not there, a failing --version; config bins first")
  func notRunnable() async throws {
    let root = try TempDataRoot()
    let home = try Home()
    defer {
      root.remove()
      home.remove()
    }
    let bin = home.path("pathbin")
    try home.file(JSPath.join(bin, "codex"), "#!/bin/sh\necho x\n", mode: 0o644)
    try home.file(home.path(".bun", "bin", "agy"), "#!/usr/bin/env node-FAKE-missing\nconsole.log(1)\n", mode: 0o755)
    let env = BotEnv(["PATH": "\(bin):/usr/bin:/bin", "HOME": home.dir])
    var cfg = try root.config()
    #expect(await Detect.detect(.claude, config: cfg, env: env, home: home.dir, systemDirs: []) == Detect.Found(id: .claude, state: .missing))
    let codex = await Detect.detect(.codex, config: cfg, env: env, home: home.dir, systemDirs: [])
    #expect(codex == Detect.Found(id: .codex, state: .notRunnable, path: JSPath.join(bin, "codex"), source: "PATH", problem: "실행 권한 없음"))
    let agy = await Detect.detect(.agy, config: cfg, env: env, home: home.dir, systemDirs: [])
    #expect(agy.state == .notRunnable && agy.source == "~/.bun/bin" && agy.problem == "node-FAKE-missing 없음 (#!/usr/bin/env node-FAKE-missing)")

    // An env-script whose interpreter IS there runs; config bins win over PATH; a failing --version is not runnable.
    _ = try home.stub(home.path("cfg"), "claude", [StubResponse(stdout: "", exitCode: 2)])
    _ = try home.stub(home.path("pathbin2"), "claude", [StubResponse(stdout: "9.9.9\n")])
    cfg.backends.bins.claude = "  ~/cfg/bin/claude "
    let env2 = BotEnv(["PATH": "\(home.path("pathbin2", "bin")):/usr/bin:/bin", "HOME": home.dir])
    let claude = await Detect.detect(.claude, config: cfg, env: env2, home: home.dir, systemDirs: [])
    #expect(claude == Detect.Found(id: .claude, state: .notRunnable, path: home.path("cfg", "bin", "claude"), source: "config", problem: "--version 실패"))
    try home.file(home.path("envbin", "agy"), "#!/usr/bin/env sh\necho 2.0.0\n", mode: 0o755)
    cfg.review.agyBin = home.path("envbin", "agy")
    let viaEnv = await Detect.detect(.agy, config: cfg, env: env, home: home.dir, systemDirs: [])
    #expect(viaEnv.state == .ok && viaEnv.version == "2.0.0" && viaEnv.login == .loggedIn, "the script exits 0 for `login --status` too")
  }

  @Test("search order: config, PATH, ~/.local/bin, system dirs, newest nvm, ~/.bun/bin, ~/.volta/bin")
  func searchOrder() throws {
    let root = try TempDataRoot()
    let home = try Home()
    defer {
      root.remove()
      home.remove()
    }
    for v in ["v18.20.1", "v20.9.0", "v20.10.0", "lts"] { try FS.mkdirp(home.path(".nvm", "versions", "node", v, "bin")) }
    var cfg = try root.config()
    cfg.review.agyBin = "agy-nightly"
    cfg.backends.bins.codex = "/opt/FAKE/codex"
    let codex = Detect.candidates(.codex, config: cfg, env: BotEnv(["PATH": "/a::/b"]), home: home.dir, systemDirs: ["/sys1"])
    #expect(codex.first?.path == "/opt/FAKE/codex" && codex.first?.source == "config" && codex.dropFirst().first?.path == "/a/codex", "an absolute path comes first, the name is still searched")
    let c = Detect.candidates(.agy, config: cfg, env: BotEnv(["PATH": "/a::/b"]), home: home.dir, systemDirs: ["/sys1"])
    #expect(c.map(\.path) == [
      "/a/agy-nightly", "/b/agy-nightly", home.path(".local", "bin", "agy-nightly"), "/sys1/agy-nightly",
      home.path(".nvm", "versions", "node", "v20.10.0", "bin", "agy-nightly"), home.path(".bun", "bin", "agy-nightly"), home.path(".volta", "bin", "agy-nightly"),
    ])
    #expect(c.map(\.source) == ["PATH", "PATH", "~/.local/bin", "/sys1", "nvm", "~/.bun/bin", "~/.volta/bin"])
  }

  @Test("claude auth status: a pretty-printed JSON object counts over the exit code; no JSON → the exit code")
  func claudeLogin() async throws {
    let root = try TempDataRoot()
    let home = try Home()
    defer {
      root.remove()
      home.remove()
    }
    let pretty = "{\n  \"loggedIn\": false,\n  \"authMethod\": \"none\"\n}\n"
    _ = try home.stub(home.path(".local"), "claude", [StubResponse(stdout: "2.1.347 (Claude Code)\n"), StubResponse(stdout: pretty)])
    let env = BotEnv(["PATH": "/usr/bin:/bin", "HOME": home.dir])
    let cfg = try root.config()
    let f = await Detect.detect(.claude, config: cfg, env: env, home: home.dir, systemDirs: [])
    #expect(f.state == .ok && f.login == .loggedOut && f.loginMethod == "none")
    _ = try home.stub(home.path("plain"), "claude", [StubResponse(stdout: "1.0.0\n"), StubResponse(stdout: "Logged in as someone\n", exitCode: 0)])
    var cfg2 = cfg
    cfg2.backends.bins.claude = home.path("plain", "bin", "claude")
    let g = await Detect.detect(.claude, config: cfg2, env: env, home: home.dir, systemDirs: [])
    #expect(g.state == .ok && g.login == .loggedIn && g.loginMethod == nil)
  }
}
