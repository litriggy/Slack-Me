// A command on a remote Rex host always waits for the approver's ✅: the approver's own request too (Pack.alwaysAsk), and
// a pack's autoExecute does not skip it. With the fake pack, then end to end: Core + LocalPack + the built slackme-bot as
// the rex server + a stub rex (never a real one). Invented ids and hosts only.
import Foundation
import SlackMeCore
import SlackMePack
import SlackMeTesting
import Testing

private func input(_ requester: String, _ threadTs: String = "1.1") -> RespondInput {
  RespondInput(channel: "C0FAKECHAN1", threadTs: threadTs, messageTs: "1.2", requester: requester, reason: .mention, thread: [])
}

/// rex run → a creation result and exit 0; rex capture → two lines; every call recorded.
private let stubRex = #"""
  case "$*" in
    *" run "*) echo '{"block_ids":["b1"],"window_id":"w1"}'; exit 0;;
    *" capture "*) printf 'tests: 3 passed\nok\n'; exit 0;;
  esac
  exit 9
  """#

@Suite("rex: a remote run always waits for ✅")
@BotActor
struct RexApprovalTests {
  @Test("alwaysAsk: the owner's own request waits for the owner's ✅ and then runs once; autoExecute does not skip it; without it the owner's request runs at once as before")
  func fakePack() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let fake = FakePack()
    fake.setAlwaysAsk(true)
    let core = try makeCore(root, pack: fake)
    let own = await core.proposal(input(OWNER_ID), ActionRecord(type: "fake_ping", fields: ["n": 7]))
    let id = try #require(own.approvalId, "an approval request, not a run")
    #expect(own.text == "please approve #\(id) (preflight ok for 7) from <@\(OWNER_ID)>")
    #expect(!fake.calls.contains { $0.hasPrefix("execute") })
    try core.bind(id, "1.5")
    #expect(try await core.decide(id, []) == nil, "nothing yet")
    #expect(try await core.decide(id, [Reaction(name: "white_check_mark", users: ["U0FAKECOLL1"])]) == nil, "only the approver's ✅ counts")
    #expect(try await core.decide(id, [Reaction(name: "white_check_mark", users: [OWNER_ID])])?.text == "pinged 7 (#\(id))")
    #expect(fake.calls.filter { $0.hasPrefix("execute") } == ["execute 7 \(id) Alex"])
    #expect(try await core.decide(id, [Reaction(name: "white_check_mark", users: [OWNER_ID])]) == nil, "never twice")

    fake.setAutoExecute(true)
    let auto = await core.proposal(input("U0FAKECOLL1", "2.1"), ActionRecord(type: "fake_ping", fields: ["n": 8]))
    #expect(auto.approvalId != nil, "autoExecute does not skip it either")

    fake.setAlwaysAsk(false)
    fake.setAutoExecute(false)
    let now = await core.proposal(input(OWNER_ID, "3.1"), ActionRecord(type: "fake_ping", fields: ["n": 9]))
    #expect(now.approvalId == nil && JSRegex(#"^pinged 9 \(#\w+\)$"#).test(now.text), "the TS rule for every other action: \(now.text)")
  }

  @Test("end to end: the owner asks for rex_run → the approval request says what runs where and rex is untouched; the owner's ✅ → rex runs it once and the post says how it went")
  func endToEnd() async throws {
    let bot = try #require(TestProducts.executable("slackme-bot"), "slackme-bot is not built (swift build first)")
    let root = try TempDataRoot()
    defer { root.remove() }
    let home = JSPath.join(root.base, "home")
    try FS.mkdirp(home)
    let stub = try StubCLI(root: JSPath.join(root.base, "stubs"))
    defer { FS.rm(stub.root, recursive: true) }
    try stub.install("rex", extraScript: stubRex)
    // The fixture config with a rex host that may run, rex = the stub.
    guard case var .object(cfgJSON) = try JSONParser.parse(try FS.readText(root.paths.configFile)) else { throw BotError("fixture config") }
    cfgJSON["rex"] = ["hosts": [["server": "devbox", "read": true, "run": true]], "bin": .string(JSPath.join(stub.binDir, "rex"))]
    try FS.writeFile(root.paths.configFile, JSONWriter.stringify(.object(cfgJSON), indent: 2))
    let env = root.env(["HOME": home])
    let pack = await LocalPack.load(cfg: try root.config(), paths: root.paths, env: env, home: home, log: { _ in }, botBinary: bot)
    let core = try makeCore(root, pack: pack, env: ["HOME": home], ids: IdSequence(prefix: "r"))

    let run = ActionRecord(type: "mcp_call", fields: ["server": "rex", "tool": "rex_run", "args": ["host": "devbox", "argv": ["make", "test"], "summary": "테스트 돌리기"]])
    let ask = await core.proposal(input(OWNER_ID), run)
    let id = try #require(ask.approvalId, "the owner's own request: still an approval request")
    #expect(ask.text.hasPrefix("<@\(OWNER_ID)>님 요청으로 실행하려는 건이에요\n테스트 돌리기 (rex.rex_run)\n"))
    #expect(ask.text.contains("사전 확인: 원격 실행 · 호스트 devbox · 명령 `make test` · 폴더 기본(홈) · 세션 기본 · 셸 없이 실행 · 끝날 때까지 최대 300초 기다려요"))
    #expect(ask.text.contains("요청 번호 `#\(id)`"))
    #expect(stub.calls("rex").isEmpty, "nothing ran on the host")
    #expect(core.approvals.get(id)?.status == .pending)

    try core.bind(id, "1.5")
    let done = try await core.decide(id, [Reaction(name: "white_check_mark", users: [OWNER_ID])])
    #expect(done?.text == "`#\(id)` devbox에서 실행했어요 · 종료 코드 0 · 블록 `b1`\n출력 (마지막 2줄)\ntests: 3 passed\nok\n테스트 돌리기 (rex.rex_run)")
    let calls = stub.calls("rex").map(\.arguments)
    #expect(calls == [
      ["--autostart=false", "--color=never", "--server=devbox", "run", "--wait", "--shell=none", "--json", "--keep-open", "--focus=false", "--label=slackme-\(id)", "--", "make", "test"],
      ["--autostart=false", "--color=never", "--server=devbox", "capture", "--block=b1", "--trim", "--unwrap"],
    ])
    #expect(core.approvals.get(id)?.status == .done)
    #expect(try await core.decide(id, [Reaction(name: "white_check_mark", users: [OWNER_ID])]) == nil && stub.calls("rex").count == 2, "never twice")

    // A host the config does not let run: refused by policy before anyone is asked.
    let other = ActionRecord(type: "mcp_call", fields: ["server": "rex", "tool": "rex_run", "args": ["host": "nope", "argv": ["ls"]]])
    let refused = await core.proposal(input("U0FAKECOLL1", "5.1"), other)
    #expect(refused.approvalId == nil && refused.text == ApprovalText.policyBlocked(["host: 설정에 없는 호스트예요 (nope)"]))
  }
}
