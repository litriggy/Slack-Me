// The state and config files as the bot writes them, pinned byte for byte under swift/Tests/Fixtures/state-files. The
// bot reads them back after a restart and the app reads them too (approvals.json and reviews.json for the dashboard and
// the supervisor's idle check, config.json everywhere), so a change in their bytes is a format change. Invented data, a
// fixed clock and fixed ids. SLACKME_WRITE_FIXTURES=1 rewrites them after a deliberate change; otherwise they must match.
import Foundation
import os
@testable import SlackMeCore
import SlackMeKit
import SlackMeReview
import SlackMeTesting
import Testing

@Suite("state files, byte for byte")
@BotActor
struct StateFilePinTests {
  static let dir = JSPath.join(TestRepo.root, "swift", "Tests", "Fixtures", "state-files")
  static let T = 1_700_000_000_000

  /// Writes the fixture (SLACKME_WRITE_FIXTURES=1) or checks it is byte-identical.
  func pin(_ name: String, _ produced: String) throws {
    let file = JSPath.join(Self.dir, name)
    if ProcessInfo.processInfo.environment["SLACKME_WRITE_FIXTURES"] == "1" {
      try FS.mkdirp(Self.dir)
      try FS.writeFile(file, produced)
    }
    #expect(produced == (try? FS.readText(file)), "\(name) is not what the bot writes (SLACKME_WRITE_FIXTURES=1 to rewrite)")
  }

  @Test("approvals.json as the core writes it: pending+bound, done+spent, failed (+ a late reply), executing — with `key`")
  func approvals() async throws {
    let root = try TempDataRoot(copyFixture: false)
    defer { root.remove() }
    let ids = OSAllocatedUnfairLock(initialState: ["a1b2c3d4", "b2c3d4e5", "c3d4e5f6", "d4e5f6a7"])
    let clock = FakeClock(Self.T)
    let ap = Approvals(ttlMs: 30 * 60_000, dir: root.paths.stateDir, clock: clock, newId: { ids.withLock { $0.removeFirst() } })
    func draft(_ n: Int, thread: String, requester: String) -> ApprovalDraft {
      ApprovalDraft(
        intent: ["type": "fake_ping", "n": .number(Double(n))], summary: "ping \(n)", amount: "\(n) FAKE", channel: "C0FAKECHAN1", threadTs: thread,
        requestMsgTs: thread, requester: requester)
    }
    let pending = try await ap.create(draft(1, thread: "1700000000.000100", requester: "UFAKE00002"))
    #expect(try ap.bindMessage(pending.id, approvalMsgTs: "1700000000.000200"))
    clock.advance(1000)
    let done = try await ap.create(draft(2, thread: "1700000001.000100", requester: "UFAKE00001"))
    _ = try ap.claimForExecution(done.id)
    try ap.finish(done.id, status: .done, result: "r2")
    try ap.addSpent(Approvals.utcDay(Self.T), "2000000000000000000")
    clock.advance(1000)
    let failed = try await ap.create(draft(3, thread: "1700000002.000100", requester: "UFAKE00001"))
    _ = try ap.claimForExecution(failed.id)
    try ap.finish(failed.id, status: .failed, result: "unlucky number")
    try ap.noteLate(failed.id, ok: true, spent: "3", text: "pinged 3 after all", at: Self.T + 9000)  // review M3
    clock.advance(1000)
    let running = try await ap.create(draft(4, thread: "1700000003.000100", requester: "UFAKE00001"))
    _ = try ap.claimForExecution(running.id)
    try pin("approvals.json", try FS.readText(root.paths.state("approvals.json")))
  }

  @Test("reviews.json as the review store writes it: queued, awaiting approval with a full result, posted, a shadow job")
  func reviews() throws {
    let root = try TempDataRoot(copyFixture: false)
    defer { root.remove() }
    let store = ReviewStore(stateDir: root.paths.stateDir)
    let result = ReviewResult(
      pr: PrInfo(
        title: "Fix the retry loop", url: "https://github.com/example-org/example-repo/pull/7", author: "colleague-FAKE",
        headSha: "0123456789abcdef0123456789abcdef01234567", baseSha: "89abcdef0123456789abcdef0123456789abcdef", base: "main", additions: 12,
        deletions: 3, isDraft: false, files: ["src/retry.ts", "test/retry.test.ts"]),
      summaryKo: "재시도 횟수가 한 번 더 돌아요", summaryEn: "The retry loop runs one extra time.",
      findings: [
        ReviewFinding(json: [
          "severity": "major", "path": "src/retry.ts", "line": 42, "inline": true, "title_ko": "재시도 한 번 더 돎", "title_en": "Off by one",
          "body_en": "The loop uses <= where < was meant.", "flow_ko": ["요청 실패", "재시도", "한 번 더"], "fix_ko": "< 로 바꾸기",
        ])
      ],
      dropped: [ReviewResult.Dropped(titleKo: "로그 문구", reasonKo: "취향 문제", alreadyRaised: false)],
      resolved: [ReviewResult.Resolved(titleKo: "타임아웃 누락", howKo: "기본값 추가")], approveBlockers: ["라인 코멘트가 있어요"],
      stats: ReviewResult.Stats(agyOk: true, agySkipped: nil, agyCandidates: 2, codeReviewOk: true, truncated: false, minutes: 4.5),
      reviewedAt: Double(Self.T + 60_000))
    let jobs: [ReviewJob] = [
      ReviewJob(
        id: "e1f2a3b4", repo: "example-org/example-repo", number: 9, requester: "UFAKE00002", channel: "C0FAKECHAN1", threadTs: "1700000100.000100",
        createdAt: Double(Self.T), status: .queued, request: "보안 쪽 위주로"),
      ReviewJob(
        id: "f2a3b4c5", repo: "example-org/example-repo", number: 7, requester: "UFAKE00002", channel: "C0FAKECHAN1", threadTs: "1700000200.000100",
        createdAt: Double(Self.T), status: .awaitingApproval, attempts: 1, result: result, docAdded: true, approvalMsgTs: "1700000300.000100",
        startedAt: Double(Self.T + 1000)),
      ReviewJob(
        id: "a3b4c5d6", repo: "example-org/example-repo", number: 5, requester: "UFAKE00001", channel: "C0FAKECHAN2", threadTs: "1700000400.000100",
        createdAt: Double(Self.T), status: .posted, attempts: 1, result: result, githubUrl: "https://github.com/example-org/example-repo/pull/5#pullrequestreview-1",
        finishedAt: Double(Self.T + 120_000), force: true),
      // Review M8: a job queued in shadow, ended there without posting (marked, terminal).
      ReviewJob(
        id: "b4c5d6e7", repo: "example-org/example-repo", number: 11, requester: "UFAKE00002", channel: "C0FAKECHAN1", threadTs: "1700000500.000100",
        createdAt: Double(Self.T), status: .notPosted, attempts: 1, note: "shadow 모드라 GitHub에 올리지 않음", finishedAt: Double(Self.T + 180_000),
        extra: ["shadow": true]),
    ]
    try store.mutate { list in list.append(contentsOf: jobs.map(\.json)) }
    #expect(store.jobs() == jobs, "the store reads its own file back")
    try pin("reviews.json", try FS.readText(root.paths.state("reviews.json")))
  }

  @Test("config.json as slackme-save writes it after a patch that adds blocks (backends, sessionMemory)")
  func config() async throws {
    let base = try TempDataRoot.makeTempDir("slackme-pin-cfg-")
    defer { FS.rm(base, recursive: true) }
    let data = JSPath.join(base, "data")
    try FS.mkdirp(JSPath.join(data, "config"))
    let file = JSPath.join(data, "config", "slackme.json")
    try FS.writeFile(file, try FS.readText(JSPath.join(TestRepo.fixtureDataRoot, "config", "slackme.json")))
    let paths = Paths(codeRoot: TestRepo.root, dataRoot: data)
    let env = BotEnv.load(paths: paths, base: ["PATH": "/usr/bin:/bin", "HOME": base, "SLACKME_DATA_ROOT": data])
    let changes: JSONValue = [
      ["path": ["backends", "slack"], "value": "webapi"],
      ["path": ["sessionMemory", "enabled"], "value": true], ["path": ["sessionMemory", "audience"], "value": "owner"],
    ]
    let op: JSONValue = [
      "kind": "config", "mode": "patch", "baseSha": .string(sha256Hex(bytes: try FS.readFile(file))), "changes": changes,
      "confirmedPaths": ["backends", "sessionMemory"],
    ]
    let reply = await Save.handle(Array(JSONWriter.stringify(op).utf8), Save.Context(paths: paths, env: env, home: base, guardBinary: "/nonexistent/slackme-guard"))
    #expect((try JSONParser.parse(reply))["ok"] == true, "\(reply)")
    let written = try FS.readText(file)
    let cfg = try ConfigLoader.parse(text: written)
    #expect(cfg.backends.slack == .webapi && cfg.sessionMemory.enabled && cfg.sessionMemory.audience == .owner)
    try pin("config.json", written)
  }
}
