// Plan §11.H (B): `slackme-guard session-event` — exit 0 and silent on garbage / missing config / unwritable state,
// the exact queue line, the work-project filter failing open. A fixture HOME only (never the real one).
import Foundation
import SlackMeGuards
import SlackMeTesting
import Testing

private let NOW = 1_768_446_245_678

private struct SessionRig {
  let root: TempDataRoot
  /// A fixture HOME ("~/work/app" roots expand against it).
  let home: String
  init(projects: [String]? = ["~/work/app"]) throws {
    root = try TempDataRoot()
    home = try TempDataRoot.makeTempDir("slackme-home-")
    if let projects {
      try writeConfig(JSONWriter.stringify(["knowledge": ["chatDecisions": ["projects": .array(projects.map { .string($0) })]]]))
    }
  }
  var queue: String { root.paths.claudeSessionsQueue }
  var env: [String: String] { root.env(["HOME": home]).vars }
  var work: String { JSPath.join(home, "work", "app", "src") }
  func writeConfig(_ text: String) throws { try FS.writeFile(root.paths.configFile, text) }
  func event(cwd: String? = nil, name: String = "SessionEnd", extra: [(String, JSONValue)] = [("reason", "prompt_input_exit")]) -> JSONValue {
    .object(JSObject(
      [("session_id", "5e55f00d-FAKE"), ("transcript_path", .string(JSPath.join(home, ".claude", "projects", "p", "s.jsonl"))), ("cwd", .string(cwd ?? work)),
       ("hook_event_name", .string(name)), ("permission_mode", "default")] + extra))
  }
  /// In-process with a fixed clock.
  func capture(_ stdin: String, env: [String: String]? = nil) -> GuardCLI.Outcome {
    GuardTest.cli(["session-event", "--data-root", root.paths.dataRoot], stdin, env: env ?? self.env, clock: FakeClock(NOW), home: home)
  }
  func lines() -> [String] { jsSplit((try? FS.readText(queue)) ?? "", "\n").filter { !$0.isEmpty } }
  func remove() {
    root.remove()
    FS.rm(home, recursive: true)
  }
}

@Suite("session-event")
struct SessionEventTests {
  @Test("a work-project session: jq's exact pointer line is appended (no content), exit 0, silent")
  func exactLine() throws {
    let r = try SessionRig()
    defer { r.remove() }
    let o = r.capture(JSONWriter.stringify(r.event()))
    #expect(o == GuardCLI.Outcome(exitCode: 0, stderr: ""))
    let transcript = JSPath.join(r.home, ".claude", "projects", "p", "s.jsonl")
    let want = #"{"session_id":"5e55f00d-FAKE","transcript_path":""# + transcript + #"","cwd":""# + r.work
      + #"","hook_event_name":"SessionEnd","reason":"prompt_input_exit","trigger":null,"at":1768446245}"# + "\n"
    #expect(try FS.readText(r.queue) == want)
    #expect(try FS.stat(r.queue).mode == 0o600)
    // PreCompact carries `trigger` (and no reason); lines are appended.
    _ = r.capture(JSONWriter.stringify(r.event(name: "PreCompact", extra: [("trigger", "auto"), ("custom_instructions", "keep it short")])))
    let second = try #require(r.lines().last)
    #expect(SessionPointer(line: second) == SessionPointer(
      sessionId: "5e55f00d-FAKE", transcriptPath: transcript, cwd: r.work, hookEventName: "PreCompact", reason: nil, trigger: "auto", at: 1_768_446_245))
    #expect(!jsIncludes(second, "keep it short") && !jsIncludes(second, "permission_mode"), "pointers only")
    #expect(r.lines().count == 2)
  }

  @Test("sessions outside the work projects are dropped early; none configured drops everything")
  func outsideProjects() throws {
    let r = try SessionRig()
    defer { r.remove() }
    #expect(r.capture(JSONWriter.stringify(r.event(cwd: JSPath.join(r.home, "side", "project")))) == GuardCLI.Outcome(exitCode: 0))
    #expect(r.capture(JSONWriter.stringify(r.event(cwd: JSPath.join(r.home, "work", "app-2")))) == GuardCLI.Outcome(exitCode: 0), "a prefix is not a parent")
    #expect(!FS.exists(r.queue))
    let none = try SessionRig(projects: nil)  // the fixture config has no chatDecisions block
    defer { none.remove() }
    #expect(none.capture(JSONWriter.stringify(none.event())) == GuardCLI.Outcome(exitCode: 0))
    #expect(!FS.exists(none.queue))
  }

  @Test("the filter fails open: a missing or invalid config still queues the pointer")
  func failsOpen() throws {
    let r = try SessionRig()
    defer { r.remove() }
    try r.writeConfig("{not json")
    _ = r.capture(JSONWriter.stringify(r.event(cwd: "/anywhere/at/all")))
    FS.rm(r.root.paths.configFile)
    _ = r.capture(JSONWriter.stringify(r.event(cwd: "/elsewhere")))
    try r.writeConfig(#"{"knowledge":{"chatDecisions":{"projects":"not an array"}}}"#)
    _ = r.capture(JSONWriter.stringify(r.event(cwd: "/third")))
    #expect(r.lines().count == 3)
  }

  @Test("garbage, null, missing pointer fields, oversize input: exit 0, silent, nothing written")
  func garbage() throws {
    let r = try SessionRig()
    defer { r.remove() }
    for stdin in ["", "garbage", "null", "[]", "5", #"{"transcript_path":"","cwd":"/w"}"#, #"{"transcript_path":"/t","cwd":""}"#, #"{"transcript_path":5,"cwd":"/w"}"#,
      #"{"session_id":"x"}"#]
    {
      #expect(r.capture(stdin) == GuardCLI.Outcome(exitCode: 0), "\(stdin)")
    }
    let big = JSONWriter.stringify(r.event(extra: [("custom_instructions", .string(String(repeating: "x", count: SessionEvent.maxEventBytes)))]))
    #expect(r.capture(big) == GuardCLI.Outcome(exitCode: 0))
    #expect(!FS.exists(r.queue))
  }

  @Test("unwritable state: exit 0, silent")
  func unwritable() throws {
    let r = try SessionRig()
    defer { r.remove() }
    var env = r.env
    env["SLACKME_TEST_STATE_DIR"] = JSPath.join(r.root.base, "no", "such", "state")
    #expect(r.capture(JSONWriter.stringify(r.event()), env: env) == GuardCLI.Outcome(exitCode: 0))
    #expect(!FS.exists(JSPath.join(r.root.base, "no")), "the state dir is never created")
  }

  @Test("the real binary through HookCommand.sessionEvent: exit 0, nothing on stdout or stderr, the line appended")
  func realBinary() async throws {
    let bin = try #require(GuardTest.binary, "slackme-guard must be built next to the tests")
    let r = try SessionRig()
    defer { r.remove() }
    let cmd = HookCommand.sessionEvent(binary: bin, dataRoot: r.root.paths.dataRoot)
    let before = jsDateNow() / 1000
    let ok = try await GuardTest.sh(cmd, event: r.event(), env: r.env)
    let after = jsDateNow() / 1000
    #expect(ok.code == 0 && ok.stdout.isEmpty && ok.stderr.isEmpty)
    let line = try #require(r.lines().first)
    let p = try #require(SessionPointer(line: line))
    #expect(p.cwd == r.work && p.hookEventName == "SessionEnd" && p.reason == "prompt_input_exit")
    #expect((p.at ?? 0) >= before && (p.at ?? 0) <= after)
    for stdin in ["garbage", "null", ""] {
      let g = try await GuardTest.sh(cmd, stdin: stdin, env: r.env)
      #expect(g.code == 0 && g.stdout.isEmpty && g.stderr.isEmpty, "\(stdin)")
    }
    // Even without a data root at all.
    let lost = try await GuardTest.sh(HookCommand.sessionEvent(binary: bin, dataRoot: "/nonexistent/data"), event: r.event(), env: ["PATH": "/usr/bin:/bin", "HOME": r.home])
    #expect(lost.code == 0 && lost.stdout.isEmpty && lost.stderr.isEmpty)
    #expect(r.lines().count == 1)
  }

  @Test("the binary follows $HOME for ~ roots (Node's os.homedir), not the account's home")
  func homeFromEnv() async throws {
    let bin = try #require(GuardTest.binary)
    let r = try SessionRig()
    defer { r.remove() }
    _ = try await GuardTest.sh(HookCommand.sessionEvent(binary: bin, dataRoot: r.root.paths.dataRoot), event: r.event(), env: r.env)
    #expect(r.lines().count == 1, "~/work/app expanded against the fixture HOME")
  }
}
