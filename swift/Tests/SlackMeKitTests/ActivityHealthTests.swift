// Ported from test/activity.test.ts (3) and test/health.test.ts (6). Each keeps its TS name. Plus health vectors.
import Foundation
import SlackMeTesting
import Testing

private func readLines(_ file: String) throws -> [JSONValue] {
  try jsSplit(jsTrim(try FS.readText(file)), "\n").map { try JSONParser.parse($0) }
}

@Suite("activity")
struct ActivityTests {
  // activity: one JSON line per event, private file, long text capped
  @Test("activity: one JSON line per event, private file, long text capped")
  func lines() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let log = ActivityLog(stateDir: root.paths.stateDir)
    log.record(.init(kind: .post, channel: "C1", threadTs: "1.1", ts: "1.2", status: "sent", text: "안녕"))
    log.record(.init(kind: .answer, channel: "D1", ts: "2.1", status: "skipped", note: "off_topic"))
    log.record(.init(kind: .post, channel: "C1", threadTs: "1.1", status: "sent", text: String(repeating: "x", count: 5000)))
    let lines = try readLines(log.file)
    #expect(lines.count == 3)
    #expect(lines[0]["kind"] == "post")
    #expect(lines[0]["text"] == "안녕")
    #expect(jsDateParseISO(lines[0]["t"]?.stringValue ?? "") != nil)
    #expect(lines[1]["text"] == nil, "a skipped message carries no text")
    #expect(jsLength(lines[2]["text"]?.stringValue ?? "") == 4000)
    #expect(try FS.stat(log.file).mode == 0o600)
  }

  // activity: a top-level post's empty threadTs is stored as absent
  @Test("activity: a top-level post's empty threadTs is stored as absent")
  func emptyThread() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let log = ActivityLog(stateDir: root.paths.stateDir)
    log.record(.init(kind: .post, channel: "D1", threadTs: "", ts: "", status: "sent", text: "hi"))
    let e = try #require(try readLines(log.file).first?.objectValue)
    #expect(!e.contains("threadTs"))
    #expect(!e.contains("ts"))
  }

  // activity: rotates past the size cap instead of growing forever
  @Test("activity: rotates past the size cap instead of growing forever")
  func rotates() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let log = ActivityLog(stateDir: root.paths.stateDir)
    try FS.writeFile(log.file, String(repeating: "y", count: 4 * 1024 * 1024 + 10))
    log.record(.init(kind: .review, status: "queued", repo: "example-org/x", number: 1))
    #expect(FS.exists(JSPath.join(root.paths.stateDir, "activity.1.jsonl")))
    let lines = try readLines(log.file)
    #expect(lines.count == 1)
    #expect(lines[0]["status"] == "queued")
  }
}

/// The CfgLike the TS health tests use, as a Config.
private let healthTestCfg: Config = {
  var c = Config.defaults
  c.repoRefreshIntervalSec = 900
  c.repoMaxAgeSec = 300
  c.answer.timeoutSec = 360
  c.knowledge.intervalSec = 1800
  c.knowledge.chatDecisions = .init(projects: ["~/x"], intervalMin: 30, model: "sonnet")
  c.review.approvalTtlHours = 24
  c.review.autoApprove = true
  c.review.timeoutMin = 25
  return c
}()

@BotActor
private func mk(_ clock: FakeClock, dir: String) -> (HealthWriter, () throws -> JSONValue) {
  let w = HealthWriter(pid: 4242, mode: .live, cfg: healthCfg(healthTestCfg), stateDir: dir, clock: clock)
  return (w, { try JSONParser.parse(try FS.readText(JSPath.join(dir, "health.json"))) })
}

@Suite("health")
struct HealthTests {
  // health: private, atomic, no tmp left behind; poll cadence defaults match poll.ts
  @Test("health: private, atomic, no tmp left behind; poll cadence defaults match poll.ts") @BotActor
  func privateAtomic() throws {
    let dir = try TempDataRoot.makeTempDir("slackme-health-")
    defer { FS.rm(dir, recursive: true) }
    let (_, read) = mk(FakeClock(1000), dir: dir)
    #expect(try FS.stat(JSPath.join(dir, "health.json")).mode == 0o600)
    #expect(try FS.readdir(dir) == ["health.json"])
    #expect(try read()["cfg"]?["poll"] == ["daySec": 180, "nightSec": 900, "dayMaxSec": 300, "dayStartHour": 8, "dayEndHour": 23])
    #expect(try read()["packStatus"] == [], "pack status lines: none until the loop sets them")
    #expect(try read()["packTitle"] == nil)
    #expect(PollCadence(poll: .init(daySec: 120, nightSec: 600, dayMaxSec: 240, dayStartHour: 9, dayEndHour: 22)).daySec == 120)
  }

  // health: a failed tick stores the class only, never the message
  @Test("health: a failed tick stores the class only, never the message") @BotActor
  func failedTick() throws {
    let dir = try TempDataRoot.makeTempDir("slackme-health-")
    defer { FS.rm(dir, recursive: true) }
    let clock = FakeClock(10_000)
    let (w, read) = mk(clock, dir: dir)
    w.tickStart()
    clock.advance(5000)
    let token = ["xoxb", "1234567890", "abcdef"].joined(separator: "-")
    w.tickEnd(error: BotError(#"MCP 호출 실패: {"result":"<@U0FAKEUSER1> 비밀 메시지 \#(token)"}"#))
    w.next(atMs: clock.nowMs() + 180_000, sec: 180)
    let raw = JSONWriter.stringify(try read())
    #expect(try read()["tick"]?["error"] == "mcp")
    #expect(try read()["tick"]?["streak"] == 1)
    #expect(try read()["failures"] == [15_000])
    #expect(!raw.contains("비밀") && !raw.contains("xoxb"), "no error text in health.json")
    w.tickStart()
    clock.advance(1000)
    w.tickEnd(.ok(found: 12, fresh: 0))
    w.next(atMs: clock.nowMs() + 180_000, sec: 180)
    #expect(try read()["tick"]?["streak"] == 0)
    #expect(try read()["tick"]?["okAt"] == 16_000)
    #expect(try read()["tick"]?["error"] == nil)
    #expect(try read()["busy"] == nil)
  }

  // health: busyWith nests inside a tick and restores after success and after a throw
  @Test("health: busyWith nests inside a tick and restores after success and after a throw") @BotActor
  func busyWith() async throws {
    let dir = try TempDataRoot.makeTempDir("slackme-health-")
    defer { FS.rm(dir, recursive: true) }
    let clock = FakeClock(50_000)
    let (w, read) = mk(clock, dir: dir)
    w.tickStart()
    try await w.busyWith(.answer, channel: "C1") { () throws in
      #expect(try read()["busy"]?["kind"] == "answer")
      #expect(try read()["busy"]?["channel"] == "C1")
    }
    #expect(try read()["busy"]?["kind"] == "tick")
    await #expect(throws: BotError.self) { try await w.busyWith(.answer, channel: "D1") { throw BotError("x") } }
    #expect(try read()["busy"]?["kind"] == "tick")
    clock.advance(7000)
    w.phase(.digest)
    #expect(try read()["busy"]?["phase"] == "digest")
    #expect(try read()["busy"]?["phaseAt"] == 57_000)
    #expect(try read()["busy"]?["since"] == 50_000, "the tick's start is kept")
    w.tickEnd(.ok(found: 0, fresh: 0))
    await w.busyWith(.answer, channel: nil) {}  // a notified message answered outside a tick
    w.setPack(title: "fake section", status: [StatusLine(label: "today", value: "1 / 10", warn: true)])
    w.next(atMs: clock.nowMs(), sec: 180)
    #expect(try read()["busy"] == nil)
    #expect(try read()["packTitle"] == "fake section")
    #expect(try read()["packStatus"] == [["label": "today", "value": "1 / 10", "warn": true]])
  }

  @Test("health: an answer beside a tick shows while it runs; when it ends the tick shows, never an idle bot") @BotActor
  func busyBesideTick() async throws {
    let dir = try TempDataRoot.makeTempDir("slackme-health-")
    defer { FS.rm(dir, recursive: true) }
    let clock = FakeClock(50_000)
    let (w, read) = mk(clock, dir: dir)
    // a notified message's answer starts first; a search tick starts while it runs and outlives it
    try await w.busyWith(.answer, channel: "C0FAKECHAN1") { () throws in
      w.tickStart()
      #expect(try read()["busy"]?["kind"] == "answer", "the answer shows while it runs")
      w.phase(.answers)
      #expect(try read()["busy"]?["kind"] == "answer")
    }
    #expect(try read()["busy"]?["kind"] == "tick", "not idle: the tick still runs")
    #expect(try read()["busy"]?["phase"] == "answers", "the phase set meanwhile is kept")
    w.tickEnd(.ok(found: 0, fresh: 0))
    w.next(atMs: clock.nowMs(), sec: 180)
    #expect(try read()["busy"] == nil)
  }

  // health: failure ring is capped at 1000
  @Test("health: failure ring is capped at 1000") @BotActor
  func ringCap() throws {
    let dir = try TempDataRoot.makeTempDir("slackme-health-")
    defer { FS.rm(dir, recursive: true) }
    let clock = FakeClock(0)
    let (w, read) = mk(clock, dir: dir)
    for _ in 0..<1010 {
      clock.advance(1)
      w.tickStart()
      w.tickEnd(error: BotError("boom"))
    }
    w.next(atMs: 0, sec: 180)
    #expect(try read()["failures"]?.arrayValue?.count == 1000)
    #expect(try read()["tick"]?["streak"] == 1010)
    #expect(try read()["tick"]?["error"] == "other")
  }

  // health: a restart keeps failure history and the last watcher signal, trimmed to 31 days
  @Test("health: a restart keeps failure history and the last watcher signal, trimmed to 31 days") @BotActor
  func restart() throws {
    let dir = try TempDataRoot.makeTempDir("slackme-health-")
    defer { FS.rm(dir, recursive: true) }
    let day = 86_400_000
    let clock = FakeClock(100 * day)
    let (w, _) = mk(clock, dir: dir)
    for dt in [-40 * day, -2 * day, -1] {
      clock.set(100 * day + dt)
      w.tickStart()
      w.tickEnd(error: BotError("x"))
    }
    w.signal()
    w.next(atMs: clock.nowMs(), sec: 180)
    clock.set(100 * day)
    let again = HealthWriter(pid: 4243, mode: .live, cfg: healthCfg(healthTestCfg), stateDir: dir, clock: clock).snapshot()
    #expect(again.failures == [98 * day, 100 * day - 1], "the 40-day-old failure is dropped")
    #expect(again.signalCount == 0, "count is per process")
    #expect(again.signalLastAt == 100 * day - 1)
    #expect(again.tick.streak == 0)
    #expect(again.pid == 4243)
    try FS.writeFile(JSPath.join(dir, "health.json"), "{broken")
    #expect(HealthWriter(pid: 1, mode: .live, cfg: healthCfg(healthTestCfg), stateDir: dir, clock: clock).snapshot().failures == [])
  }

  // classifyError: the failure shapes a tick can end with
  @Test("classifyError: the failure shapes a tick can end with")
  func classify() {
    // a ZodError: its message is the issue array, so it starts with "["
    let zerr: ConfigError
    do {
      _ = try ConfigLoader.parse(text: #"{"trigger":{"channels":["bad"]}}"#)
      Issue.record("expected a ZodError")
      return
    } catch { zerr = error }
    #expect(JSRegex(#"^\s*\["#).test(zerr.jsMessage))
    #expect(classifyError(zerr) == .parse)
    #expect(classifyError(BotError("Bad escaped character in JSON at position 12 (line 1 column 13)", name: "SyntaxError")) == .parse)
    #expect(classifyError(BotError("JSON 없음")) == .parse)
    #expect(classifyError(BotError("claude timed out after 360s")) == .timeout)
    #expect(classifyError(BotError("MCP 호출 실패: …")) == .mcp)
    #expect(classifyError(message: "weird", name: nil, isError: false) == .other)
  }

  @Test("health vectors: classifyError and healthCfg")
  func vectors() throws {
    let bad = Vectors.check(try Vectors.load("health")) { v in
      switch v.fn {
      case "classifyError":
        if let s = v["nonError"]?.stringValue { return .string(classifyError(message: s, name: nil, isError: false).rawValue) }
        return .string(classifyError(BotError(v["message"]?.stringValue ?? "", name: v["name"]?.stringValue ?? "Error")).rawValue)
      case "healthCfg":
        let root = try TempDataRoot()
        defer { root.remove() }
        var c = try root.config()
        if let p = v["poll"]?.objectValue {
          let r = RecordReader(.object(p))
          c.poll = .init(daySec: r.int("daySec"), nightSec: r.int("nightSec"), dayMaxSec: r.int("dayMaxSec"), dayStartHour: r.int("dayStartHour"), dayEndHour: r.int("dayEndHour"))
        }
        if let cd = v["chatDecisions"]?.objectValue {
          let r = RecordReader(.object(cd))
          c.knowledge.chatDecisions = .init(projects: r.strings("projects"), intervalMin: r.int("intervalMin"), model: r.string("model"))
        }
        c.review.approvalTtlHours = v["approvalTtlHours"]?.numberValue ?? 24
        c.review.autoApprove = v["autoApprove"]?.boolValue ?? false
        return .object(healthCfg(c))
      default: throw BotError("unknown fn \(v.fn)")
      }
    }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")
  }
}
