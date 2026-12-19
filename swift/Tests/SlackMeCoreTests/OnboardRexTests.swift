// `slackme-bot onboard discover`'s Rex part: the owner's Rex host labels (`rex hosts list --json`) from a stub rex first on
// PATH, with a fixture HOME and no system dirs (a real rex on this Mac is never reached). Invented hosts only.
import Foundation
@testable import SlackMeCore
import SlackMeKit
import SlackMeTesting
import Testing

private struct RexRig {
  let root: TempDataRoot
  let stub: StubCLI
  let home: String

  init() throws {
    root = try TempDataRoot(copyFixture: false)
    stub = try StubCLI()
    home = JSPath.join(root.base, "home")
    try FS.mkdirp(home)
  }

  func remove() {
    root.remove()
    FS.rm(stub.root, recursive: true)
  }

  func ctx() -> OnboardContext {
    let env = BotEnv.load(paths: root.paths, base: ["PATH": stub.path(), "HOME": home, "SLACK_USER_TOKEN": "xoxp-FAKE-from-the-shell", "USER": "fakeowner"])
    var c = OnboardContext(paths: root.paths, env: env, home: home, guardBinary: "/nonexistent/slackme-guard", systemDirs: [], clock: FakeClock(0))
    c.statusTimeout = .seconds(60)  // a busy machine can be slow to start a stub
    return c
  }

  func discover(_ args: [String]) async throws -> String {
    JSONWriter.stringify(await Onboard.run(try Onboard.parse(["discover", "--no-slack", "--no-repos"] + args), ctx()))
  }
}

@Suite("onboard discover: Rex hosts")
struct OnboardRexTests {
  @Test("--no-rex turns the part off (on by default); once only; discover's option only")
  func options() throws {
    #expect(try Onboard.parse(["discover"]).rex)
    #expect(try Onboard.parse(["discover", "--no-rex", "--no-slack"]) == .init(sub: .discover, slack: false, rex: false))
    for bad in [["discover", "--no-rex", "--no-rex"], ["status", "--no-rex"], ["login", "--no-rex"]] {
      #expect(throws: Onboard.UsageError.self, "\(bad)") { try Onboard.parse(bad) }
    }
  }

  @Test("the labels: from a list or an object's hosts, each a value rex.hosts takes as a server, once ignoring case; anything else is no list")
  func labels() {
    #expect(OnboardRex.labels(#"[{"id":"host:1","label":"devbox","url":"https://x.example"},{"label":"Studio"},"plain",{"label":"DEVBOX"},{"label":"has space"},{"label":"-x"},{"id":"no label"},3]"#)
      == ["devbox", "Studio", "plain"])
    #expect(OnboardRex.labels(#"{"hosts":[{"label":"devbox"}],"home":"x"}"#) == ["devbox"])
    #expect(OnboardRex.labels(#"{"hosts":[]}"#) == [])
    #expect(OnboardRex.labels("not json") == nil && OnboardRex.labels(#"{"other":[]}"#) == nil && OnboardRex.labels("3") == nil)
    let many = "[" + (0..<60).map { #"{"label":"h\#($0)"}"# }.joined(separator: ",") + "]"
    #expect(OnboardRex.labels(many)?.count == OnboardRex.maxHosts)
  }

  @Test("discover: rex hosts list --json without autostart, in the owner's HOME with no secret; labels only; missing rex is no problem; a failure says so")
  func discover() async throws {
    let r = try RexRig()
    defer { r.remove() }
    #expect(try await r.discover([]) == #"{"ok":true,"profile":null,"channels":[],"repos":[],"rex":{"available":false,"hosts":[]},"problems":[]}"#)
    try r.stub.install("rex", responses: [StubResponse(stdout: #"[{"id":"host:1","label":"devbox","url":"https://devbox.example"},{"label":"studio"}]"# + "\n")])
    #expect(try await r.discover([]) == #"{"ok":true,"profile":null,"channels":[],"repos":[],"rex":{"available":true,"hosts":["devbox","studio"]},"problems":[]}"#)
    let c = try #require(r.stub.calls("rex").last)
    #expect(c.arguments == ["--autostart=false", "--color=never", "hosts", "list", "--json"])
    #expect(c.environment["HOME"] == r.home && c.environment["USER"] == "fakeowner" && c.environment["SLACK_USER_TOKEN"] == nil)
    #expect(c.environment["PATH"]?.hasPrefix(r.stub.binDir + ":") == true)
    #expect(try await r.discover(["--no-rex"]) == #"{"ok":true,"profile":null,"channels":[],"repos":[],"problems":[]}"#)
    #expect(r.stub.calls("rex").count == 1, "--no-rex runs nothing")
    try r.stub.install("rex", responses: [StubResponse(stderr: "Error: no server\n", exitCode: 4)])
    #expect(try await r.discover([]) == #"{"ok":true,"profile":null,"channels":[],"repos":[],"rex":{"available":true,"hosts":[],"error":"Rex 호스트 목록을 읽지 못했어요 · Rex가 켜져 있는지 확인해 주세요"},"problems":[]}"#)
  }
}
