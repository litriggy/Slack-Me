// Agent C: the core's pure functions against the TS vectors (scripts/parity/core-answer.ts, core-approvals.ts).
import Foundation
import SlackMeCore
import SlackMeTesting
import Testing

@Suite("core vectors")
struct CoreVectorTests {
  private func strings(_ v: Vector, _ k: String) -> String { v[k]?.stringValue ?? "" }

  @Test("core-answer: parseAnswer (no pack), styleGuard, toMrkdwn, replyBody, toMarkdown, out, stripMentions, wantsAck")
  func answer() async throws {
    let vectors = try Vectors.load("core-answer")
    #expect(vectors.count > 100)
    // parseAnswer runs the pack step: collect outside Vectors.check (which is synchronous).
    var parsed: [String: JSONValue] = [:]
    for v in vectors where v.fn == "parseAnswer" {
      let raw = strings(v, "raw")
      parsed[raw] = await Answer.parse(raw, pack: NoPack()).json
    }
    let bad = Vectors.check(vectors) { v in
      switch v.fn {
      case "parseAnswer": return parsed[strings(v, "raw")] ?? .null
      case "MAX_ACTIONS": return .number(Double(Answer.maxActions))
      case "styleGuard": return .string(Answer.styleGuard(strings(v, "s")))
      case "toMrkdwn": return .string(Answer.toMrkdwn(strings(v, "s")))
      case "replyBody":
        let body = Answer.replyBody(strings(v, "reply"))
        return ["markdown": .string(body), "mrkdwn": .string(Answer.toMrkdwn(body))]
      case "toMarkdown": return .string(CoreText.toMarkdown(strings(v, "s")))
      case "outMarkdown": return .string(Egress.redact(CoreText.toMarkdown(strings(v, "s"))))
      case "stripMentions": return .string(CoreText.stripMentions(strings(v, "s")))
      case "wantsAck":
        let thread = (v["thread"]?.arrayValue ?? []).map { t in
          ThreadLine(user: t["user"]?.stringValue ?? "", text: t["text"]?.stringValue ?? "", ts: t["ts"]?.stringValue ?? "", isBot: t["isBot"]?.boolValue ?? false)
        }
        let reason = try #require(TriggerReason(rawValue: strings(v, "reason")))
        return .bool(CoreText.wantsAck(reason: reason, requester: strings(v, "requester"), messageTs: strings(v, "messageTs"), thread: thread, ownerId: strings(v, "ownerId")))
      default: throw BotError("unknown fn \(v.fn)")
      }
    }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")
  }

  @Test("core-gates: parseVerdict, parseRoute")
  func gates() throws {
    let bad = Vectors.check(try Vectors.load("core-gates")) { v in
      switch v.fn {
      case "parseVerdict": return .string(Scope.parseVerdict(strings(v, "raw")).rawValue)
      case "parseRoute": return Router.parse(strings(v, "raw")).json
      default: throw BotError("unknown fn \(v.fn)")
      }
    }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")
  }

  @Test("core-signal: parseSignal (a JSON null body: TS throws, Swift reads nothing)")
  func signal() throws {
    let vectors = try Vectors.load("core-signal")
    let bad = Vectors.check(vectors) { v in
      let ref = Signal.parse(strings(v, "body"))
      if v.output["error"] != nil {
        // TS crashes on `null` (a TypeError after the 204); Swift must read it as an empty pointer instead.
        #expect(ref == SignalRef(), "\(v.location)")
        return v.output
      }
      return ref.json
    }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")
    #expect(vectors.contains { $0.output["error"] != nil }, "the null-body vector is still there")
  }

  @Test("core-approvals: utcDay and approvals.json after a fixed sequence (key order, spent strings)")
  func approvals() async throws {
    let vectors = try Vectors.load("core-approvals")
    let bad = Vectors.check(vectors, fn: "utcDay") { v in .string(Approvals.utcDay(Int(v["ms"]?.numberValue ?? 0))) }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")

    let seq = try #require(vectors.first { $0.fn == "sequence" })
    let root = try TempDataRoot(copyFixture: false)
    defer { root.remove() }
    let t0 = Int(seq["T0"]?.numberValue ?? 0)
    let clock = FakeClock(t0)
    let ids = OSAllocatedIdQueue(["a0a0a0a0", "b1b1b1b1", "c2c2c2c2"])
    let ap = Approvals(ttlMs: seq["ttl"]?.numberValue ?? 0, dir: root.paths.stateDir, clock: clock, newId: { ids.next() })
    let base = RecordReader(seq["base"] ?? .null)
    func draft(_ intent: JSObject, _ summary: String, _ amount: String?, approvalMsgTs: String? = nil) -> ApprovalDraft {
      ApprovalDraft(
        intent: intent, summary: summary, amount: amount, channel: base.string("channel"), threadTs: base.string("threadTs"),
        requestMsgTs: base.string("requestMsgTs"), approvalMsgTs: approvalMsgTs ?? base.string("approvalMsgTs"), requester: base.string("requester"))
    }
    var ops = JSObject()
    let a = try await ap.create(draft(["type": "fake_ping", "n": 1], "ping 1", "1 FAKE"))
    clock.set(t0 + 1000)
    let b = try await ap.create(draft(["type": "fake_ping", "to": "x", "n": 2], "ping 2", nil))
    ops["bindA"] = .bool(try ap.bindMessage(a.id, approvalMsgTs: "1700000000.000300"))
    ops["bindAAgain"] = .bool(try ap.bindMessage(a.id, approvalMsgTs: "1700000000.000400"))
    ops["pending"] = .strings(ap.pending().map(\.id))
    ops["byMsg"] = .optional(ap.byApprovalMsg(channel: "C0FAKECHAN1", ts: "1700000000.000300")?.id)
    let claimed = try ap.claimForExecution(a.id)
    if case let .claimed(r)? = claimed { ops["claimA"] = .string(r.status.rawValue) } else { ops["claimA"] = claimed == .expired ? "expired" : .null }
    ops["claimAAgain"] = try ap.claimForExecution(a.id) == nil ? .null : "claimed"
    try ap.finish(a.id, status: .done, result: "r1")
    let thread = base.string("threadTs")
    ops["recentSameInside"] = .optional(try await ap.recentSame(["n": 1, "type": "fake_ping"], threadTs: thread, now: t0 + 29 * 60_000)?.id)
    ops["recentSameOutside"] = .optional(try await ap.recentSame(["n": 1, "type": "fake_ping"], threadTs: thread, now: t0 + 31 * 60_000)?.id)
    ops["recentSameOtherThread"] = .optional(try await ap.recentSame(["n": 1, "type": "fake_ping"], threadTs: "1.1", now: t0)?.id)
    clock.set(t0 + 61 * 60_000 + 1000)
    ops["claimBExpired"] = try ap.claimForExecution(b.id) == .expired ? "expired" : .null
    let c = try await ap.create(draft(["type": "fake_ping", "n": 3], "ping 3", "3 FAKE", approvalMsgTs: "1700000000.000500"))
    ops["rejectC"] = .bool(try ap.reject(c.id))
    ops["rejectCAgain"] = .bool(try ap.reject(c.id))
    try ap.addSpent("2026-01-15", "5")
    try ap.addSpent("2026-01-15", "7")
    try ap.addSpent("2026-01-16", "123456789012345678901234567890")
    ops["spent15"] = .string(try ap.spentToday("2026-01-15"))
    ops["spent17"] = .string(try ap.spentToday("2026-01-17"))
    try ap.finish("nope0000", status: .failed, result: "x")

    let tags = [(a.id, "<a>"), (b.id, "<b>"), (c.id, "<c>")]
    func norm(_ s: String) -> String { tags.reduce(s) { x, t in jsSplit(x, t.0).joined(separator: t.1) } }
    #expect(Vectors.same(try JSONParser.parse(norm(JSONWriter.stringify(.object(ops)))), seq.output["ops"] ?? .null), "ops: \(JSONWriter.stringify(.object(ops)))")
    // Swift records also carry `key` (the action key at creation): compare the file without it.
    var file = try JSONParser.parse(try FS.readText(JSPath.join(root.paths.stateDir, "approvals.json")))
    let keys = (file["approvals"]?.arrayValue ?? []).compactMap { $0["key"]?.stringValue }
    #expect(keys == [#"{"n":1,"type":"fake_ping"}"#, #"{"n":2,"to":"x","type":"fake_ping"}"#, #"{"n":3,"type":"fake_ping"}"#], "stableKey on create")
    if case var .object(o) = file {
      o["approvals"] = .array((o["approvals"]?.arrayValue ?? []).map { r in
        guard case var .object(x) = r else { return r }
        _ = x.removeValue(forKey: "key")
        return .object(x)
      })
      file = .object(o)
    }
    #expect(norm(JSONWriter.stringify(file, indent: 2)) == seq.output["file"]?.stringValue)
  }
}

/// Fixed approval ids for the sequence test.
final class OSAllocatedIdQueue: @unchecked Sendable {
  private let lock = NSLock()
  private var ids: [String]
  init(_ ids: [String]) { self.ids = ids }
  func next() -> String {
    lock.lock()
    defer { lock.unlock() }
    return ids.isEmpty ? "ffffffff" : ids.removeFirst()
  }
}
