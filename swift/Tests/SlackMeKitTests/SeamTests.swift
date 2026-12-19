// The cross-agent seams added before wave 1: HookCommand, ChildEnvs/ClaudeCLI, ReviewPages/SiteAnchor, GuardFiles,
// SessionProjects/paths, ClaudeResultLine, the contract additions, and the argv normalisation convention.
import Foundation
import SlackMeTesting
import Testing

/// Scratch dirs for the vectors' {state} {data} {code} placeholders.
private struct Dirs {
  let root: TempDataRoot
  var paths: Paths { root.paths }
  /// slackme-guard beside a bot binary under the code root.
  var binary: String { HookCommand.binary(besides: JSPath.join(paths.codeRoot, "swift", ".build", "debug", "slackme-bot")) }
  init() throws { root = try TempDataRoot() }
  func materialize(_ s: String) -> String {
    jsSplit(jsSplit(jsSplit(s, "{state}").joined(separator: paths.stateDir), "{data}").joined(separator: paths.dataRoot), "{code}").joined(separator: paths.codeRoot)
  }
  /// The vector's hook specs built the Swift way.
  func specs(_ v: JSONValue?) -> [HookSpec] {
    (v?.arrayValue ?? []).map { s in
      let r = RecordReader(s)
      let sub = HookCommand.Sub(rawValue: r.string("sub"))!
      let args = r.strings("args").map(materialize)
      if r.optString("onFailure") == "block" {
        return HookCommand.guardHook(sub, matcher: r.string("matcher"), binary: binary, dataRoot: paths.dataRoot, args: args)
      }
      return HookSpec(event: r.string("event"), matcher: r.string("matcher"), command: HookCommand.command(sub, binary: binary, dataRoot: paths.dataRoot, args: args), timeout: r.int("timeout"), onFailure: r.optString("onFailure"))
    }
  }
  /// An env as sorted [key, value] pairs, dirs normalised (what the exporter records).
  func pairs(_ e: [String: String]) -> JSONValue {
    .array(e.keys.sorted().jsSorted().map { k in [.string(k), .string(Vectors.normalizeArgv([e[k]!], paths: paths)[0])] })
  }
}

private func strings(_ v: JSONValue?) -> [String] { (v?.arrayValue ?? []).compactMap(\.stringValue) }
private func dict(_ v: JSONValue?) -> [String: String] {
  var d: [String: String] = [:]
  for (k, x) in v?.objectValue ?? JSObject() { d[k] = x.stringValue ?? "" }
  return d
}

@Suite("seams vectors")
struct SeamVectorTests {
  @Test("ChildEnvs.sandbox / ChildEnvs.connector equal claude.ts sandboxEnv / connector-env.ts connectorEnv")
  func childEnvs() throws {
    let d = try Dirs()
    defer { d.root.remove() }
    let bad = Vectors.check(try Vectors.load("childenv")) { v in
      let env = BotEnv(dict(v["env"]))
      switch v.fn {
      case "sandboxEnv": return d.pairs(ChildEnvs.sandbox(paths: d.paths, env: env))
      case "connectorEnv": return d.pairs(ChildEnvs.connector(env: env, stripEnv: strings(v["stripEnv"]), extra: dict(v["extra"]).mapValues(d.materialize)))
      default: throw BotError("unknown fn \(v.fn)")
      }
    }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")
    #expect(FS.exists(JSPath.join(d.paths.sandboxHome, ".claude")) && FS.exists(JSPath.join(d.paths.sandboxHome, "tmp")), "dirs created like TS")
    // Private: the pack's strip fragments (skipped without the golden files).
    if let priv = try Vectors.loadPrivate("childenv-private") {
      let bad = Vectors.check(priv) { v in
        d.pairs(ChildEnvs.connector(env: BotEnv(dict(v["env"])), stripEnv: strings(v["stripEnv"]), extra: dict(v["extra"])))
      }
      #expect(bad.isEmpty, "\(bad.count) private childenv vectors differ")
    }
  }

  @Test("HookCommand: settings JSON per TS call site, shq, and the shared argv normalisation")
  func hooks() throws {
    let d = try Dirs()
    defer { d.root.remove() }
    let bad = Vectors.check(try Vectors.load("hooks")) { v in
      switch v.fn {
      case "settings":
        return .string(Vectors.normalizeArgv(["--settings", HookCommand.settingsJSON(d.specs(v["specs"]))], paths: d.paths)[1])
      case "shq": return .string(HookCommand.shq(v["s"]?.stringValue ?? ""))
      case "normalizeArgv":
        let settings = HookCommand.settingsJSON(d.specs(v["specs"]))
        let argv = strings(v["argv"]).map { $0 == "{settings}" ? settings : d.materialize($0) }
        return .strings(Vectors.normalizeArgv(argv, paths: d.paths))
      default: throw BotError("unknown fn \(v.fn)")
      }
    }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")
  }

  @Test("SiteAnchor.of, SessionProjects.workProject, Paths.reviewClone equal site.ts / chat-decisions.ts / review-tour.ts")
  func kitPaths() throws {
    let d = try Dirs()
    defer { d.root.remove() }
    let home = "/tmp/slackme-vectors/home-public"  // the exporter's HOME is named home-public too
    let bad = Vectors.check(try Vectors.load("kitpaths")) { v in
      switch v.fn {
      case "siteAnchor": return .string(SiteAnchor.of(repo: v["repo"]?.stringValue ?? "", number: v["number"]?.intValue ?? 0))
      case "workProject":
        func sub(_ s: String) -> String { jsSplit(s, "{home}").joined(separator: home) }
        return .optional(SessionProjects.workProject(cwd: sub(v["cwd"]?.stringValue ?? ""), roots: strings(v["roots"]), home: sub(v["home"]?.stringValue ?? ""), currentDirectory: "/"))
      case "cloneDir": return .string(Vectors.normalizeArgv([d.paths.reviewClone(repo: v["repo"]?.stringValue ?? "")], paths: d.paths)[0])
      default: throw BotError("unknown fn \(v.fn)")
      }
    }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")
  }
}

@Suite("seams units")
struct SeamUnitTests {
  @Test("HookCommand: quoted command, guard and session-event forms; parse is the inverse; empty matcher left out")
  func hookCommand() {
    let bin = "/Applications/Slack Me.app/Contents/MacOS/slackme-guard"
    #expect(HookCommand.binary(besides: "/Applications/Slack Me.app/Contents/MacOS/slackme-bot") == bin)
    let cmd = HookCommand.command(.site, binary: bin, dataRoot: "/data/it's", args: ["/state/site-expect.json"])
    #expect(cmd == #"'/Applications/Slack Me.app/Contents/MacOS/slackme-guard' site --data-root '/data/it'\''s' '/state/site-expect.json'"#)
    #expect(HookCommand.guardCommand(.send, binary: bin, dataRoot: "/d").hasSuffix(" || exit 2"))
    #expect(HookCommand.sessionEvent(binary: bin, dataRoot: "/d") == "'\(bin)' session-event --data-root '/d' || true")
    let parsed = HookCommand.parse(HookCommand.guardCommand(.site, binary: bin, dataRoot: "/data/it's", args: ["/s/x y.json"]))
    #expect(parsed == HookCommand.Parsed(binary: bin, sub: .site, dataRoot: "/data/it's", args: ["/s/x y.json"]))
    #expect(HookCommand.parse("'/x/node' --import 'tsx' '/x/send-guard.ts' || exit 2") == nil)
    let h = HookCommand.guardHook(.reviewBash, matcher: "Bash", binary: bin, dataRoot: "/d")
    #expect(h.event == "PreToolUse" && h.timeout == 120 && h.onFailure == "block")
    let session = HookSpec(event: "SessionEnd", matcher: "", command: HookCommand.sessionEvent(binary: "/b/slackme-guard", dataRoot: "/d"), timeout: HookCommand.sessionEventTimeout, onFailure: nil)
    let json = HookCommand.settingsJSON([session, HookSpec(event: "PreCompact", matcher: "", command: "x", timeout: 5, onFailure: nil)])
    #expect(json == #"{"hooks":{"SessionEnd":[{"hooks":[{"type":"command","command":"'/b/slackme-guard' session-event --data-root '/d' || true","timeout":5}]}],"PreCompact":[{"hooks":[{"type":"command","command":"x","timeout":5}]}]}}"#)
  }

  @Test("ClaudeCLI.executable: backends.bins.claude trimmed and ~-expanded, else claude")
  func claudeCLI() throws {
    var cfg = Config.defaults
    #expect(ClaudeCLI.executable(cfg) == "claude")
    cfg.backends.bins.claude = "  ~/bin/claude "
    #expect(ClaudeCLI.executable(cfg, home: "/Users/h") == "/Users/h/bin/claude")
    cfg.backends.bins.claude = "   "
    #expect(ClaudeCLI.executable(cfg) == "claude")
    #expect(try ConfigLoader.parse(text: #"{"backends":{"bins":{"claude":"/opt/claude"}}}"#).backends.bins.claude == "/opt/claude")
  }

  @Test("ChildEnvs.connector: a pack fragment that does not compile strips everything (fail closed)")
  func connectorFailClosed() {
    let env = BotEnv(["PATH": "/bin", "HOME": "/h"])
    #expect(ChildEnvs.connector(env: env, stripEnv: ["("], extra: ["X": "1"]) == ["X": "1"])
    #expect(ChildEnvs.connector(env: env, stripEnv: ["HOM"]) == ["PATH": "/bin"])
  }

  @Test("ClaudeResultLine: the last non-empty line as JSON; result/subtype/cost as TS reads them")
  func claudeResult() throws {
    let out = "noise\n{\"type\":\"x\"}\n{\"is_error\":false,\"result\":\"넵\",\"total_cost_usd\":0.0123,\"duration_ms\":1500,\"structured_output\":{\"a\":1}}\n\n  "
    let line = try #require(ClaudeResultLine.last(in: out))
    #expect(!line.isError && line.result == "넵" && line.costUsd == 0.0123 && line.durationMs == 1500 && line.structured == ["a": 1])
    let err = try #require(ClaudeResultLine.last(in: #"{"is_error":true,"subtype":"error_max_turns","result":null}"#))
    #expect(err.isError && err.result == "" && err.resultOrSubtype == "error_max_turns")
    #expect(ClaudeResultLine.last(in: "Error: not json") == nil)
    #expect(ClaudeResultLine.last(in: "") == nil)
    #expect(ClaudeResultLine.last(in: "5")?.result == "")
  }

  @Test("contract additions: TextRequest.schema, ReviewStageRequest.cwd, ModelOutput.raw, required(schema:), reviewB on argv")
  func contractAdditions() {
    #expect(TextRequest(prompt: "p", system: "s", model: "m", timeoutSec: 1).schema == nil)
    #expect(TextRequest(prompt: "p", system: "s", model: "m", timeoutSec: 1, schema: SessionRecord.jsonSchema).schema != nil)
    #expect(ReviewStageRequest(stage: .verify, prompt: "p", model: "m", timeout: .seconds(1), jobDir: "/j").cwd == nil)
    #expect(ModelOutput(text: "x").raw == nil)
    #expect(!RoleEligibility.required(.reviewB).contains(.promptOffArgv), "stage B's prompt is on argv today")
    #expect(RoleEligibility.required(.reviewVerify).contains(.promptOffArgv))
    #expect(RoleEligibility.required(.text, schema: true).contains(.structuredOutput) && !RoleEligibility.required(.text).contains(.structuredOutput))
  }

  @Test("Pack.unavailable (NoPack nil, FakePack settable), PackExecuteInterrupted and ApprovalText.interrupted")
  func packInterrupted() {
    #expect(NoPack().unavailable == nil)
    #expect(FakePack().unavailable == nil && FakePack(unavailable: "host exited").unavailable == "host exited")
    let e = PackExecuteInterrupted(reason: "timed out after 300s")
    #expect(jsMessage(e).contains("직접 확인해 주세요") && jsMessage(e).contains("timed out after 300s"))
    let t = ApprovalText.interrupted("a1b2c3d4")
    #expect(t == "`#a1b2c3d4` 실행 중에 끊겨서 결과를 몰라요 직접 확인해 주세요")
    let banned = JSRegex(#"\*\*|(^|\s)\*[^*\s][^*\n]*\*(\s|$)|[•—!]"#, "m")
    #expect(!banned.test(t), "the messages.ts style")
  }

  @Test("guard files: DocsExpectation / SiteExpectation keep TS field names and order; a broken file reads as none")
  func guardFiles() throws {
    let docs = DocsExpectation(docId: "d", bodyId: "b", sha: "s", createdAt: 5)
    #expect(JSONWriter.stringify(docs.json) == #"{"docId":"d","bodyId":"b","sha":"s","createdAt":5}"#)
    var used = docs
    used.anchorId = "a.1"
    used.used = true
    #expect(JSONWriter.stringify(used.json) == #"{"docId":"d","bodyId":"b","anchorId":"a.1","sha":"s","createdAt":5,"used":true}"#)
    #expect(DocsExpectation(json: used.json) == used)
    #expect(DocsExpectation(json: ["docId": "d"]) == nil)
    #expect(DocsExpectation.envVar == "DOCS_EXPECT_FILE" && DocsExpectation.file(stateDir: "/s") == "/s/docs-expect.json")
    let site = SiteExpectation(slug: "sl", path: "/p/index.html", sha: "h", createdAt: 1, uses: 1)
    #expect(JSONWriter.stringify(site.json) == #"{"slug":"sl","path":"/p/index.html","sha":"h","createdAt":1,"uses":1}"#)
    #expect(SiteExpectation(json: site.json) == site)
    #expect(SiteExpectation.file(stateDir: "/s") == "/s/site-expect.json" && SiteExpectation.resultFile(stateDir: "/s") == "/s/site-publish-result.json")
  }

  @Test("paths: the session queue, a relative cwd resolves against the working directory")
  func paths() {
    let p = Paths(codeRoot: "/c", dataRoot: "/d", stateDir: "/s")
    #expect(p.claudeSessionsQueue == "/s/claude-sessions.queue")
    #expect(SessionProjects.workProject(cwd: "app/x", roots: ["/w/app"], home: "/w", currentDirectory: "/w") == "app")
    #expect(SessionProjects.workProject(cwd: "/w/app/x", roots: ["app"], home: "/w", currentDirectory: "/w") == "app")
  }

  @Test("service fakes: maybeRecordSessions is recorded; ReviewPages fake records renders and tours") @BotActor
  func fakes() async throws {
    let k = FakeKnowledgeService()
    await k.maybeRecordSessions(secrets: [])
    #expect(k.calls == ["sessions"])
    let pages: any ReviewPages = FakeReviewPages()
    #expect(SiteAnchor.of(repo: "example-org/example-repo", number: 7) == "example-repo-7")
    let job = ReviewJob(id: "j", repo: "o/r", number: 7, requester: "U", channel: "C", threadTs: "1", createdAt: 0, status: .posted)
    let result = ReviewResult(
      pr: PrInfo(title: "t", url: "u", author: "a", headSha: "abcdef1234", base: "main", additions: 1, deletions: 1, isDraft: false, files: []),
      summaryKo: "", summaryEn: "", findings: [], dropped: [], approveBlockers: [],
      stats: .init(agyOk: true, agyCandidates: 0, codeReviewOk: true, truncated: false, minutes: 1), reviewedAt: 1)
    #expect(pages.renderSite([SiteEntry(repo: "o/r", number: 7, status: .posted, result: result)], updatedAtMs: 0).contains("fake"))
    #expect(try await pages.writeTour(job: job, result: result) == "/tmp/r-7-abcdef1.html")
  }
}
