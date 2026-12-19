// REVIEW-W2 addendum H2: the hook canary — no connector — and its `slackme-guard verify` hook, against a stub claude
// that runs the --settings PreToolUse hook on the Read it is asked for, the way Claude Code does. Temp roots only.
import Darwin
import Foundation
import SlackMeGuards
import SlackMeTesting
import Testing

private let NOW = 1_768_446_245_678  // 2026-01-15T03:04:05.678Z

private func realPath(_ p: String) -> String? {
  guard let r = realpath(p, nil) else { return nil }
  defer { free(r) }
  return String(cString: r)
}

/// A stub claude: `--version` prints <mode>/version.txt (else 2.1.346); a -p run takes its hook from --settings, the file
/// from the prompt, and runs the hook on that Read (<mode>/skip-hook: no hook; <mode>/other-file: it reads /etc/hosts).
private func hookingClaude(mode: String) -> String {
  #"""
  m='\#(mode)'
  if [ "$1" = "--version" ]; then if [ -f "$m/version.txt" ]; then cat "$m/version.txt"; else echo "2.1.346 (Claude Code)"; fi; exit 0; fi
  settings=""; prev=""
  for a in "$@"; do if [ "$prev" = "--settings" ]; then settings="$a"; fi; prev="$a"; done
  printf '%s' "$settings" > "$STUB_CALL_DIR/settings.json"
  hook=$(/usr/bin/plutil -extract hooks.PreToolUse.0.hooks.0.command raw -o - "$STUB_CALL_DIR/settings.json")
  file=$(sed -n 's/^Use the Read tool exactly once to read the file \(.*\), then reply with one word: done\.$/\1/p' "$STUB_CALL_DIR/stdin")
  [ -f "$m/other-file" ] && file=/etc/hosts
  printf '{"tool_name":"Read","tool_input":{"file_path":"%s"}}' "$file" > "$STUB_CALL_DIR/event.json"
  if [ -f "$m/skip-hook" ]; then code=0; else /bin/sh -c "$hook" < "$STUB_CALL_DIR/event.json" > "$STUB_CALL_DIR/hook.out" 2> "$STUB_CALL_DIR/hook.err"; code=$?; fi
  echo "$code" > "$STUB_CALL_DIR/hook.code"
  printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"done"}'
  exit 0
  """#
}

@Suite("hook canary: wave-2 security", .serialized)
struct SecHookCanaryTests {
  @Test("slackme-guard verify: MATCH for this run's Read, MISMATCH otherwise, always blocks, writes only under its own --data-root")
  func verifySub() throws {
    let dir = try TempDataRoot.makeTempDir("slackme-verify-")
    defer { FS.rm(dir, recursive: true) }
    let clock = FakeClock(NOW)
    let argv = ["verify", "--data-root", dir, "n1FAKE"]
    let read: JSONValue = ["tool_name": "Read", "tool_input": ["file_path": .string(JSPath.join(dir, "work", HookCanary.fileName(nonce: "n1FAKE")))]]
    #expect(GuardTest.cli(argv, event: read, env: [:], clock: clock) == GuardCLI.Outcome(exitCode: 2, stderr: "slackme-guard verify: MATCH — 점검이라 막았습니다"))
    let others: [String] = [
      JSONWriter.stringify(["tool_name": "Bash", "tool_input": ["command": "cat canary-n1FAKE.txt"]]),
      JSONWriter.stringify(["tool_name": "Read", "tool_input": ["file_path": "/etc/hosts"]]),
      JSONWriter.stringify(["tool_name": "Read", "tool_input": ["file_path": .string(JSPath.join(dir, HookCanary.fileName(nonce: "n0FAKE")))]]),
      "not json",
    ]
    for o in others {
      #expect(GuardTest.cli(argv, o, env: [:], clock: clock) == GuardCLI.Outcome(exitCode: 2, stderr: "slackme-guard verify: MISMATCH — 점검이라 막았습니다"))
    }
    let mismatch = "2026-01-15T03:04:05.678Z MISMATCH n1FAKE\n"
    #expect(try FS.readText(HookVerify.log(dataRoot: dir)) == "2026-01-15T03:04:05.678Z MATCH n1FAKE\n" + String(repeating: mismatch, count: 4))
    // No --data-root (never the bot's own data root from its env), an empty one, or no nonce: it blocks, writes nothing.
    let other = try TempDataRoot.makeTempDir("slackme-verify-env-")
    defer { FS.rm(other, recursive: true) }
    for bad in [["verify"], ["verify", "--data-root", "", "n1FAKE"], ["verify", "--data-root", other]] {
      let r = GuardTest.cli(bad, event: read, env: ["SLACKME_DATA_ROOT": other], clock: clock)
      #expect(r.exitCode == 2 && r.stderr == "slackme-guard verify: --data-root와 nonce가 없어 막았습니다", "\(bad)")
    }
    #expect(!FS.exists(JSPath.join(other, "state")))
  }

  @Test("the hook canary passes on a claude that runs --settings PreToolUse hooks in -p (no connector): sandbox env, haiku, Read only, its own state; fails when hooks are skipped or the call differs")
  func canaryEndToEnd() async throws {
    let bin = try #require(GuardTest.binary, "slackme-guard must be built next to the tests")
    let root = try TempDataRoot()
    let stub = try StubCLI()
    let mode = try TempDataRoot.makeTempDir("slackme-hookmode-")
    defer {
      root.remove()
      stub.remove()
      FS.rm(mode, recursive: true)
    }
    try stub.install("claude", extraScript: hookingClaude(mode: mode))
    let env = root.env(["PATH": stub.path()])
    let cfg = try root.config()
    let gate = ClaudeVersionGate.hooks(paths: root.paths, env: env, cfg: cfg, guardBinary: bin, home: "/home/fake", clock: FakeClock(NOW))
    let v = await gate.verify()
    #expect(v == ClaudeVersionGate.Verdict(executable: realPath(JSPath.join(stub.binDir, "claude")), problem: nil))
    #expect(GuardCanaryState(stateDir: root.paths.stateDir, name: HookCanary.stateName).passedVersion == "2.1.346")
    #expect(!FS.exists(GuardCanaryState.file(stateDir: root.paths.stateDir)), "the connector gate's state is its own")

    let calls = stub.calls("claude")
    let i = try #require(calls.firstIndex { $0.arguments.first == "-p" })
    let run = calls[i]
    #expect(Array(run.arguments.prefix(9)) == ["-p", "--model", "haiku", "--output-format", "json", "--permission-mode", "dontAsk", "--allowedTools", "Read(./**)"])
    let s = try #require(run.arguments.firstIndex(of: "--settings"))
    let settings = try JSONParser.parse(run.arguments[s + 1])
    let group = settings["hooks"]?["PreToolUse"]?.arrayValue?.first
    let hook = group?["hooks"]?.arrayValue?.first
    #expect(group?["matcher"] == "Read" && hook?["onFailure"] == "block")
    #expect(hook?["command"]?.stringValue.map { $0.hasPrefix(HookCommand.shq(bin) + " verify --data-root ") && $0.hasSuffix(" || exit 2") } == true)
    #expect(run.environment["HOME"] == ChildEnvs.bot(paths: root.paths, env: env)["HOME"] && run.environment["CLAUDE_CONFIG_DIR"] == JSPath.join(root.paths.sandboxHome, ".claude") && run.environment["SLACKME_TEST_STATE_DIR"] == nil)
    #expect(jsEndsWith(run.cwd, "/work") && jsIncludes(run.stdinText, "/canary-") && jsEndsWith(run.stdinText, "then reply with one word: done."))
    let callDir = JSPath.join(stub.root, "calls", "claude", "\(i)")
    #expect(jsTrim(try FS.readText(JSPath.join(callDir, "hook.code"))) == "2")
    #expect(try FS.readText(JSPath.join(callDir, "hook.err")) == "slackme-guard verify: MATCH — 점검이라 막았습니다")
    let left = (try? FS.readdir(JSPath.join(root.paths.stateDir, "hook-canary"))) ?? []
    #expect(!left.contains { $0.hasPrefix("run-") }, "the run root is removed: \(left)")
    #expect(await gate.check() == nil && stub.calls("claude").filter { $0.arguments.first == "-p" }.count == 1, "a passed version runs no canary again")

    // claude updated to a build that skips hooks in -p: the new version fails; nothing guarded may run on it.
    try FS.writeFile(JSPath.join(mode, "version.txt"), "2.1.400 (Claude Code)\n")
    try FS.writeFile(JSPath.join(mode, "skip-hook"), "")
    #expect(await gate.check() == "claude 2.1.400: 가드 canary 실패 (claude가 PreToolUse 훅을 실행하지 않음 (hook canary: 기록 없음))")
    // A model that reads something else: the hook ran, but not on the canary's Read.
    FS.rm(JSPath.join(mode, "skip-hook"))
    try FS.writeFile(JSPath.join(mode, "other-file"), "")
    let fresh = ClaudeVersionGate.hooks(paths: root.paths, env: env, cfg: cfg, guardBinary: bin, home: "/home/fake", clock: FakeClock(NOW))
    #expect(await fresh.check() == "claude 2.1.400: 가드 canary 실패 (verify 훅은 실행됐지만 canary가 시킨 Read가 아니었음)")
    #expect(GuardCanaryState(stateDir: root.paths.stateDir, name: HookCanary.stateName).passedVersion == "2.1.346")
  }
}
