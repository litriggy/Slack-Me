// TS parity vectors (scripts/parity/guards-review.ts, guards-hooks.ts): the pure review-guard checks and the TS hook
// scripts run as Claude Code runs them, replayed through ReviewBash / DocsPolicy / GuardCLI.
import Foundation
import SlackMeGuards
import SlackMeTesting
import Testing

private let NOW = 1_768_446_245_678

private func report(_ bad: [VectorMismatch]) -> Comment { "\(bad.count) mismatches\n\(bad.prefix(8).map(\.description).joined(separator: "\n"))" }

/// The vector's text with {state}-style tags replaced by this run's dirs (the exporter recorded <state> etc.).
private func materialize(_ s: String, _ p: Paths) -> String {
  jsSplit(jsSplit(jsSplit(s, "<state>").joined(separator: p.stateDir), "<data>").joined(separator: p.dataRoot), "<code>").joined(separator: p.codeRoot)
}

private func normalized(_ s: String, _ p: Paths) -> String { Vectors.normalizeArgv([s], paths: p)[0] }

@Suite("guard vectors")
struct GuardVectorTests {
  @Test("review-guard.ts parseCommand / reviewBashProblem: TS vectors")
  func reviewBash() throws {
    let vectors = try Vectors.load("guards-reviewbash")
    #expect(vectors.count > 300)
    let bad = Vectors.check(vectors) { v in
      let cmd = v["cmd"]?.stringValue ?? ""
      switch v.fn {
      case "parseCommand":
        switch ReviewBash.parseCommand(cmd) {
        case let .problem(p): return ["problem": .string(p)]
        case let .segments(segs):
          return ["segments": .array(segs.map { ["argv": .strings($0.argv), "after": .string($0.after.rawValue)] })]
        }
      case "reviewBashProblem": return .optional(ReviewBash.problem(cmd))
      default: throw BotError("unknown fn \(v.fn)")
      }
    }
    #expect(bad.isEmpty, report(bad))
  }

  @Test("review-guard.ts docsCallProblem: TS vectors (incl. JS duck typing and throws)")
  func docs() throws {
    let vectors = try Vectors.load("guards-docs")
    #expect(vectors.count > 40)
    let bad = Vectors.check(vectors, fn: "docsCallProblem") { v in
      let tool: JSONValue? = v["toolUndefined"] == .bool(true) ? nil : v["tool"]
      return .optional(try DocsPolicy.problem(toolName: tool, input: v["input"], expectation: v["exp"] ?? .null, nowMs: NOW))
    }
    #expect(bad.isEmpty, report(bad))
  }

  @Test("hooks/send-guard.ts run by Claude Code: TS vectors through `slackme-guard send`")
  func sendHook() throws {
    let vectors = try Vectors.load("guards-hooks").filter { $0.fn == "send" }
    #expect(vectors.count > 40)
    let bad = Vectors.check(vectors) { v in
      let root = try TempDataRoot()
      defer { root.remove() }
      let entries: [JSONValue] = (v["entries"]?.arrayValue ?? []).map { e in
        [
          "channel": e["channel"] ?? "", "threadTs": e["threadTs"] ?? "", "sha": .string(Outbox.digest(e["text"]?.stringValue ?? "")),
          "createdAt": .number(Double(NOW) - (e["ageMs"]?.numberValue ?? 0)), "used": e["used"] ?? false,
        ]
      }
      try FS.writeFile(root.paths.state("outbox.json"), JSONWriter.stringify(.array(entries), indent: 2))
      var extra: [String: String] = [:]
      for (k, x) in v["env"]?.objectValue ?? JSObject() { extra[k] = x.stringValue ?? "" }
      let o = GuardCLI.run(
        argv: ["send", "--data-root", root.paths.dataRoot], stdin: Array((v["stdin"]?.stringValue ?? "").utf8), env: root.env(extra).vars,
        clock: FakeClock(NOW), home: "/home/fake", cwd: "/", executablePath: "/x/slackme-guard")
      let after = try JSONParser.parse(FS.readText(root.paths.state("outbox.json"))).arrayValue ?? []
      let log = jsSplit((try? FS.readText(root.paths.state("guard-verify.log"))) ?? "", "\n").filter { !$0.isEmpty }.map { jsSlice($0, jsIndexOf($0, " ") + 1) }
      return [
        "code": .number(Double(o.exitCode)), "stderr": .string(normalized(o.stderr, root.paths)), "used": .array(after.map { $0["used"] ?? .null }),
        "verifyLog": .strings(log),
      ]
    }
    #expect(bad.isEmpty, report(bad))
  }

  @Test("hooks/docs-guard.ts, site-guard.ts, site-result.ts, review-bash-guard.ts: TS vectors through `slackme-guard`")
  func otherHooks() throws {
    let vectors = try Vectors.load("guards-hooks").filter { $0.fn != "send" }
    #expect(vectors.count > 40)
    let createdAt = JSRegex(#""createdAt":-?\d+"#)
    let at = JSRegex(#"^\{"at":\d+"#)
    let bad = Vectors.check(vectors) { v in
      let root = try TempDataRoot()
      defer { root.remove() }
      let p = root.paths
      let stdin = Array(materialize(v["stdin"]?.stringValue ?? "", p).utf8)
      func run(_ argv: [String], env: [String: String] = [:]) -> GuardCLI.Outcome {
        GuardCLI.run(argv: argv, stdin: stdin, env: env, clock: FakeClock(NOW), home: "/home/fake", cwd: "/", executablePath: "/x/slackme-guard")
      }
      func outcome(_ o: GuardCLI.Outcome) -> [(String, JSONValue)] { [("code", .number(Double(o.exitCode))), ("stderr", .string(normalized(o.stderr, p)))] }
      func writeExpectation(_ file: String) throws {
        guard let tpl = v["file"]?.stringValue else { return }
        let age = Int(v["ageMs"]?.numberValue ?? 0)
        try FS.writeFile(file, jsReplaceAll(materialize(tpl, p), "__CREATED__", String(NOW - age)), mode: 0o600)
      }
      func readMasked(_ file: String, _ re: JSRegex, _ with: String) -> JSONValue {
        guard let t = try? FS.readText(file) else { return .null }
        return .string(normalized(re.replace(t, with: with), p))
      }
      switch v.fn {
      case "docs":
        let file = DocsExpectation.file(stateDir: p.stateDir)
        try writeExpectation(file)
        let o = run(["docs", "--data-root", p.dataRoot], env: v["withEnv"] == .bool(true) ? [DocsExpectation.envVar: file] : [:])
        return .object(JSObject(outcome(o) + [("after", readMasked(file, createdAt, #""createdAt":"<createdAt>""#))]))
      case "site":
        let page = JSPath.join(p.stateDir, "site-page", "index.html")
        try FS.mkdirp(JSPath.dirname(page))
        try FS.writeFile(page, v["page"]?.stringValue ?? "")
        let file = SiteExpectation.file(stateDir: p.stateDir)
        try writeExpectation(file)
        let o = run(["site", "--data-root", p.dataRoot, file])
        return .object(JSObject(outcome(o) + [("after", readMasked(file, createdAt, #""createdAt":"<createdAt>""#))]))
      case "siteResult":
        let file = SiteExpectation.resultFile(stateDir: p.stateDir)
        let o = run(["site-result", "--data-root", p.dataRoot, file])
        return .object(JSObject(outcome(o) + [("written", readMasked(file, at, #"{"at":"<at>""#))]))
      case "reviewBash":
        return .object(JSObject(outcome(run(["review-bash", "--data-root", p.dataRoot]))))
      default: throw BotError("unknown fn \(v.fn)")
      }
    }
    #expect(bad.isEmpty, report(bad))
  }
}
