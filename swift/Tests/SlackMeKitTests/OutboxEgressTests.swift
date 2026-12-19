// outbox.ts (enqueue/consume, byte-exact file rewrites), the egress gates, stableKey/actionKey: against the vectors.
import Foundation
import SlackMeTesting
import Testing

@Suite("outbox")
struct OutboxTests {
  /// Writes `before` as TS did: nil → no file, a string → those bytes, else JSON.stringify(before, null, 2).
  private func write(_ before: JSONValue?, _ file: String) throws {
    switch before {
    case nil, .null?: FS.rm(file)
    case let .string(raw)?: try FS.writeFile(file, raw)
    case let v?: try FS.writeFile(file, JSONWriter.stringify(v, indent: 2))
    }
  }

  @Test("outbox vectors: seal (enqueue) and consume rewrite outbox.json byte for byte; the verdict text")
  func vectors() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let clock = FakeClock(PostedWorld.now)
    let outbox = Outbox(stateDir: root.paths.stateDir, clock: clock)
    let file = outbox.store.file
    let vs = try Vectors.load("outbox")
    // consumeTwice starts from one fresh entry the exporter wrote before its two calls.
    try write(.array([["channel": "D1", "threadTs": "", "sha": .string(Outbox.digest("top")), "createdAt": .number(Double(PostedWorld.now - 1000)), "used": false]]), file)
    var twiceStarted = false
    let bad = Vectors.check(vs) { v in
      let channel = v["channel"]?.stringValue ?? ""
      let text = v["text"]?.stringValue ?? ""
      func fileNow() -> JSONValue { FS.exists(file) ? .string((try? FS.readText(file)) ?? "") : .null }
      switch v.fn {
      case "enqueue":
        clock.set(v["now"]?.intValue ?? 0)
        try write(v["before"], file)
        let sealed = try outbox.seal(channel: channel, threadTs: v["threadTs"]?.stringValue ?? "", text: text)
        #expect(sealed.sha == Outbox.digest(text) && sealed.text == text && sealed.channel == channel)
        return ["file": fileNow()]
      case "consume":
        clock.set(v["now"]?.intValue ?? 0)
        try write(v["before"], file)
        let verdict = try outbox.consume(channel: channel, threadTs: v["threadTs"]?.stringValue, text: text)
        return ["verdict": .optional(verdict), "file": fileNow()]
      case "consumeTwice":
        if !twiceStarted {
          twiceStarted = true
          clock.set(PostedWorld.now)
          try write(.array([["channel": "D1", "threadTs": "", "sha": .string(Outbox.digest("top")), "createdAt": .number(Double(PostedWorld.now - 1000)), "used": false]]), file)
        }
        let verdict = try outbox.consume(channel: channel, threadTs: v["threadTs"]?.stringValue, text: text)
        return ["verdict": .optional(verdict), "file": fileNow()]
      default: throw BotError("unknown fn \(v.fn)")
      }
    }
    #expect(bad.isEmpty, "\(bad.count) outbox vectors differ:\n\(bad.prefix(4).map(\.description).joined(separator: "\n"))")
  }

  @Test("verify mode sees an unused entry without consuming it (send-guard SEND_GUARD_VERIFY)")
  func verifyMode() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let outbox = Outbox(stateDir: root.paths.stateDir)
    _ = try outbox.seal(channel: "C1", threadTs: "1.1", text: " 넵 ")
    #expect(outbox.hasUnused(channel: "C1", threadTs: "1.1", text: "넵"))
    #expect(try outbox.consume(channel: "C1", threadTs: "1.1", text: "넵") == nil)
    #expect(!outbox.hasUnused(channel: "C1", threadTs: "1.1", text: "넵"))
    #expect(try outbox.consume(channel: "C1", threadTs: "1.1", text: "넵") == Outbox.notInOutbox)
  }
}

@Suite("egress and keys")
struct EgressKeyTests {
  @Test("egress vectors: redact, containsPrivateTerm, privateTerms, egressProblem")
  func egress() throws {
    let bad = Vectors.check(try Vectors.load("egress")) { v in
      func list(_ k: String) -> [String] { (v[k]?.arrayValue ?? []).compactMap(\.stringValue) }
      switch v.fn {
      case "redact": return .string(Egress.redact(v["s"]?.stringValue ?? "", secrets: list("secrets")))
      case "containsPrivateTerm": return .optional(Egress.containsPrivateTerm(v["text"]?.stringValue ?? "", terms: list("terms")))
      case "privateTerms": return .strings(Egress.privateTerms(env: BotEnv(v["PRIVATE_TERMS"]?.stringValue.map { ["PRIVATE_TERMS": $0] } ?? [:])))
      case "egressProblem": return .optional(Egress.problem(v["text"]?.stringValue ?? "", secrets: list("secrets"), privateTerms: list("privateTerms")))
      default: throw BotError("unknown fn \(v.fn)")
      }
    }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")
  }

  @Test("knownSecrets: env values of 16+ chars named TOKEN/SECRET/PASSWORD/API_KEY, then the pack's secret files")
  func knownSecrets() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let keyFile = JSPath.join(root.base, "signer.key")
    try FS.writeFile(keyFile, "  0xabcdefabcdefabcdefabcdef \n")
    let env = BotEnv([
      "SLACK_BOT_TOKEN": "xoxb-0000000000-FAKE", "SHORT_TOKEN": "short", "MY_PASSWORD": "pppppppppppppppp", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
      "SIGNER_KEY_FILE": keyFile,
    ])
    #expect(Egress.knownSecrets(env: env, secretFileEnvs: ["SIGNER_KEY_FILE", "MISSING_FILE"]) == ["pppppppppppppppp", "xoxb-0000000000-FAKE", "0xabcdefabcdefabcdefabcdef"])
  }

  @Test("stableKey / actionKey / describeAction vectors (no pack: sorted JSON, JSON.stringify)")
  func keys() async throws {
    let vs = try Vectors.load("stablekey")
    var bad: [String] = []
    for v in vs {
      let value = try JSONParser.parse(v["text"]?.stringValue ?? "")
      let actual: String
      switch v.fn {
      case "stableKey": actual = stableKey(value)
      case "actionKey": actual = try await PackActions.key(value, pack: NoPack())
      case "describeAction": actual = try await PackActions.describe(ActionRecord(value.objectValue!)!, pack: NoPack())
      default: actual = "?"
      }
      if !Vectors.same(.string(actual), v.output) { bad.append("\(v.location) \(v.fn): expected \(v.output) actual \(actual)") }
    }
    #expect(bad.isEmpty, "\(bad.joined(separator: "\n"))")
  }

  @Test("pack actions: the type's pack parses it; no pack → the TS refusal texts")
  func packActions() async throws {
    let none = try await PackActions.parse(["type": "fake_ping", "n": 3], pack: NoPack())
    #expect(none == .failed("type: 지원하지 않는 action (fake_ping)"))
    let fake = FakePack()
    #expect(try await PackActions.parse(["type": "fake_ping", "n": 3], pack: fake) == .ok(ActionRecord(type: "fake_ping", fields: ["n": 3])))
    #expect(try await PackActions.parse(["type": "other"], pack: fake) == .failed("type: Invalid discriminator value. Expected 'fake_ping'"))
    #expect(try await PackActions.key(["type": "fake_ping", "n": 3], pack: fake) == "ping:3")
    #expect(try await PackActions.key(["type": "nobody_FAKE", "b": 1, "a": 2], pack: fake) == #"{"a":2,"b":1,"type":"nobody_FAKE"}"#)
    #expect(try await PackActions.describe(ActionRecord(type: "nobody_FAKE"), pack: fake) == #"{"type":"nobody_FAKE"}"#)
    #expect(try await PackActions.amount(ActionRecord(type: "fake_ping", fields: ["n": 3]), pack: fake) == "3 FAKE")
  }
}
