// config.ts loadConfig parity (zod output, issues, ZodError.message) plus the Swift-only blocks (backends,
// sessionMemory) that TS keeps as unknown keys.
import Foundation
import SlackMeTesting
import Testing

/// Top-level blocks only Swift validates (TS passes them through untouched).
private let swiftOnly: Set<String> = ["backends", "sessionMemory"]

@Suite("config")
struct ConfigTests {
  @Test("loadConfig: the parsed config, or the zod issues and ZodError message, exactly as TS")
  func loadConfigVectors() throws {
    let vs = try Vectors.load("config").filter { $0.fn == "loadConfig" }
    #expect(vs.count >= 40)
    var bad: [String] = []
    for v in vs {
      let text = v["text"]?.stringValue ?? ""
      let expected = v.output
      do {
        let cfg = try ConfigLoader.parse(text: text)
        guard expected["ok"] == true else {
          bad.append("\(v.location): Swift accepted what TS refused: \(jsSlice(text, 0, 120))")
          continue
        }
        if !Vectors.same(cfg.json, expected["config"] ?? .null) {
          bad.append("\(v.location): config differs\n  expected \(jsSlice(JSONWriter.stringify(expected["config"] ?? .null), 0, 400))\n  actual   \(jsSlice(JSONWriter.stringify(cfg.json), 0, 400))")
        }
      } catch {
        if expected["ok"] == true {
          // Allowed only for the Swift-only blocks (TS never validates them): every issue must be under one.
          let issues = error.issues ?? []
          let onlySwift = !issues.isEmpty && issues.allSatisfy { swiftOnly.contains($0.path.first?.stringValue ?? "") }
          if !onlySwift { bad.append("\(v.location): Swift refused what TS accepted: \(error.jsMessage)") }
          continue
        }
        if expected["name"]?.stringValue != error.jsName || expected["message"]?.stringValue != error.jsMessage {
          bad.append("\(v.location): error differs\n  expected \(expected["name"] ?? .null) \(jsSlice(expected["message"]?.stringValue ?? "", 0, 300))\n  actual   \(error.jsName) \(jsSlice(error.jsMessage, 0, 300))")
        }
        let issues: JSONValue = error.issues.map { .array($0.map { .object($0.object) }) } ?? .null
        if !Vectors.same(issues, expected["issues"] ?? .null) { bad.append("\(v.location): issues differ") }
      }
    }
    #expect(bad.isEmpty, "\(bad.count) config vectors differ:\n\(bad.prefix(6).joined(separator: "\n"))")
  }

  @Test("postMode: POST_MODE in the environment wins, exactly \"live\" or \"shadow\" after trim")
  func postModeVectors() throws {
    let base = Config.defaults
    let bad = Vectors.check(try Vectors.load("config"), fn: "postMode") { v in
      var cfg = base
      cfg.trigger.postMode = Config.PostMode(rawValue: v["configPostMode"]?.stringValue ?? "live")!
      let env = BotEnv(v["POST_MODE"]?.stringValue.map { ["POST_MODE": $0] } ?? [:])
      return .string(postMode(cfg, env: env).rawValue)
    }
    #expect(bad.isEmpty, "\(bad)")
  }

  @Test("a missing config file reads as Node's ENOENT message")
  func missingFile() {
    #expect(throws: ConfigError.read(message: "ENOENT: no such file or directory, open '/nonexistent/slackme.json'")) {
      try ConfigLoader.load(file: "/nonexistent/slackme.json")
    }
  }

  @Test("the fixture data root loads (principal Alex, review example-org/*, channel filter applied)")
  func fixture() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let cfg = try root.config()
    #expect(cfg.principal.name == "Alex")
    #expect(cfg.review.repos == ["example-org/*"])
    #expect(cfg.trigger.questionChannels == ["C0FAKECHAN2"])
    #expect(cfg.trigger.postMode == .shadow)
  }

  @Test("backends: the Slack transport and the CLI paths; roles and models are no settings (RoleEligibility fixes them)")
  func backends() throws {
    let d = Config.defaults.backends
    #expect(d.slack == .connector && d.bins == Config.Bins())
    let ok = try ConfigLoader.parse(text: #"{"backends":{"bins":{"claude":"/opt/claude","codex":"/x/codex"},"slack":"webapi"}}"#)
    #expect(ok.backends.bins.claude == "/opt/claude" && ok.backends.bins.codex == "/x/codex" && ok.backends.slack == .webapi)
    // agy's path has one key, review.agyBin; a key that is no setting is refused, not dropped.
    for (text, path) in [
      (#"{"backends":{"bins":{"agy":"/opt/agy"}}}"#, ["backends", "bins"]), (#"{"backends":{"roles":{"answer":"claude"}}}"#, ["backends"]),
      (#"{"backends":{"models":{"claude":"opus"}}}"#, ["backends"]),
    ] {
      let e = try #require(throws: ConfigError.self) { try ConfigLoader.parse(text: text) }
      #expect(e.issues?.first?.object["code"] == "unrecognized_keys" && e.issues?.first?.object["path"] == .strings(path), "\(text)")
    }
    // No Gemini anywhere: an unknown key is refused, not dropped.
    let g = try #require(throws: ConfigError.self) { try ConfigLoader.parse(text: #"{"backends":{"bins":{"gemini":"/x"}}}"#) }
    #expect(g.issues?.first?.object == JSObject([
      ("code", "unrecognized_keys"), ("keys", ["gemini"]), ("path", ["backends", "bins"]), ("message", #"Unrecognized key: "gemini""#),
    ]))
  }

  @Test("importers is no setting: the key loads as any unknown top-level block, kept raw")
  func importersGone() throws {
    let cfg = try ConfigLoader.parse(text: #"{"importers":{"codex":{"enabled":true}}}"#)
    #expect(cfg[block: "importers"] == ["codex": ["enabled": true]])
  }

  @Test("sessionMemory: absent → the named defaults; present → typed; invalid → zod-style issues under sessionMemory")
  func sessionMemory() throws {
    let d = Config.defaults.sessionMemory
    #expect(d == Config.SessionMemory())
    #expect(!d.enabled && d.record == .init(decisions: true, results: true, process: true) && d.audience == .answer)
    #expect(d.idleMin == 30 && d.intervalMin == 30 && d.model == "sonnet" && d.maxChunksPerRun == 4)
    #expect(d.keepSessions == 200 && d.keepDays == 180 && d.retention == .archive)

    let full = try ConfigLoader.parse(
      text: #"{"sessionMemory":{"enabled":true,"record":{"results":false},"audience":"owner","idleMin":45,"keepDays":30,"retention":"delete"}}"#)
    let m = full.sessionMemory
    #expect(m.enabled && m.record.decisions && !m.record.results && m.record.process && m.audience == .owner)
    #expect(m.idleMin == 45 && m.intervalMin == 30 && m.keepDays == 30 && m.retention == .delete)
    // The raw block stays in the TS-equivalent output, as TS keeps unknown top-level keys.
    #expect(full.json["sessionMemory"]?["audience"] == "owner")

    let e = try #require(throws: ConfigError.self) {
      try ConfigLoader.parse(text: #"{"sessionMemory":{"enabled":"yes","audience":"everyone","idleMin":0,"record":{"decisions":1,"x":true},"keepDays":1.5,"retention":"shred","other":1}}"#)
    }
    #expect(e.issues?.map(\.pathString) == [
      "sessionMemory.enabled", "sessionMemory.record.decisions", "sessionMemory.record", "sessionMemory.audience",
      "sessionMemory.idleMin", "sessionMemory.keepDays", "sessionMemory.retention", "sessionMemory",
    ])
    #expect(e.issues?.last?.message == #"Unrecognized key: "other""#)
    #expect(e.jsName == "ZodError" && e.jsMessage.hasPrefix("[\n  {"))
    #expect(throws: ConfigError.self) { try ConfigLoader.parse(text: #"{"sessionMemory":null}"#) }
  }

  @Test("mcpServers: absent → none; present → typed in the file's order with defaults; the raw block stays; old blocks still load")
  func mcpServers() throws {
    #expect(Config.defaults.mcpServers.isEmpty)
    let cfg = try ConfigLoader.parse(text: #"""
      {"mcpServers":{
        "fake-chain":{"command":"~/bin/fake-mcp","args":["--net","dev"],"env":{"FAKE_RPC":"http://127.0.0.1:1"},"tools":["get_balance","chain_info"]},
        "fake-tx":{"command":"/opt/fake/mcp-tx","secretEnv":["FAKE_KEY_FILE"],"approvalTools":["send_tx"],"preflight":{"send_tx":"simulate_tx"},"timeoutSec":300}}}
      """#)
    #expect(cfg.mcpServers.map(\.id) == ["fake-chain", "fake-tx"])
    let chain = cfg.mcpServers[0]
    let tx = cfg.mcpServers[1]
    #expect(
      chain == Config.MCPServer(
        id: "fake-chain", command: "~/bin/fake-mcp", args: ["--net", "dev"], env: [(key: "FAKE_RPC", value: "http://127.0.0.1:1")],
        tools: ["get_balance", "chain_info"]))
    #expect(chain.timeoutSec == 60 && chain.secretEnv.isEmpty && chain.approvalTools.isEmpty && chain.preflight.isEmpty)
    #expect(tx.command == "/opt/fake/mcp-tx" && tx.args.isEmpty && tx.env.isEmpty && tx.secretEnv == ["FAKE_KEY_FILE"] && tx.timeoutSec == 300)
    #expect(tx.preflightTool(for: "send_tx") == "simulate_tx" && tx.preflightTool(for: "simulate_tx") == nil)
    #expect(cfg.json["mcpServers"]?["fake-tx"]?["timeoutSec"] == 300, "the raw block stays in the TS-equivalent output")
    #expect(cfg.json["mcpServers"]?["fake-chain"]?["timeoutSec"] == nil, "defaults are not written into it")
    // An old install's own blocks (chain, ops) are unknown top-level keys: they still load, and change nothing.
    let old = try ConfigLoader.parse(text: #"{"chain":{"rpc":"http://127.0.0.1:1"},"ops":{"host":"example-host"}}"#)
    #expect(old.mcpServers.isEmpty && old.json["chain"]?["rpc"] == "http://127.0.0.1:1")
    #expect(try ConfigLoader.parse(text: #"{"mcpServers":{}}"#).mcpServers.isEmpty)
  }

  @Test("mcpServers: a bad id, tool or env name, key or shape is a zod-style issue; the rules between fields are custom issues")
  func mcpServersInvalid() throws {
    func issues(_ block: String) -> [String] {
      do {
        _ = try ConfigLoader.parse(text: #"{"mcpServers":"# + block + "}")
        return []
      } catch {
        return (error.issues ?? []).map { "\($0.pathString): \($0.message)" }
      }
    }
    #expect(issues(#"[]"#) == ["mcpServers: Invalid input: expected record, received array"])
    #expect(issues(#"{"Fake_Chain":{"command":"/x"},"-x":{"command":"/x"},"ok":{"command":"/x"}}"#) == [
      "mcpServers.Fake_Chain: Invalid key in record", "mcpServers.-x: Invalid key in record",
    ])
    #expect(issues(#"{"a":{"args":"x","tools":["has space"],"approvalTools":[1],"env":{"1X":"v","OK":2},"secretEnv":["A-B"],"timeoutSec":0,"other":true}}"#) == [
      "mcpServers.a.command: Invalid input: expected string, received undefined",
      "mcpServers.a.args: Invalid input: expected array, received string",
      "mcpServers.a.env.1X: Invalid key in record",
      "mcpServers.a.env.OK: Invalid input: expected string, received number",
      #"mcpServers.a.secretEnv.0: Invalid string: must match pattern /^[A-Za-z_][A-Za-z0-9_]*$/"#,
      #"mcpServers.a.tools.0: Invalid string: must match pattern /^[A-Za-z0-9_-]{1,64}$/"#,
      "mcpServers.a.approvalTools.0: Invalid input: expected string, received number",
      "mcpServers.a.timeoutSec: Too small: expected number to be >0",
      #"mcpServers.a: Unrecognized key: "other""#,
    ])
    #expect(issues(#"{"a":{"command":"bin/fake"},"b":{"command":"~/"},"c":{"command":"~/x","tools":["t","u"],"approvalTools":["u","v"],"secretEnv":["K"],"preflight":{"t":"x","v":"u"},"autoExecute":["v","w"]},"d":{"command":"~/y","approvalTools":["send"],"autoExecute":["send"]}}"#) == [
      "mcpServers.a.command: Invalid command: must be an absolute path or start with ~/",
      "mcpServers.b.command: Invalid command: must be an absolute path or start with ~/",
      #"mcpServers.c.approvalTools.0: "u" is also in tools: a tool is either read-only (tools) or approved first (approvalTools)"#,
      #"mcpServers.c.preflight.t: "t" is not in approvalTools"#,
      #"mcpServers.c.preflight.v: "u" is an approval tool: a preflight must be read-only"#,
      #"mcpServers.c.autoExecute.1: "w" is not in approvalTools: only an approval tool can run without the ✅"#,
      "mcpServers.c.secretEnv: Invalid secretEnv: a server with tools is started by claude from its MCP config, so it gets no secrets (put the secret tools on a server of their own)",
      #"mcpServers.d.autoExecute.0: "send" has no preflight: a tool runs without the ✅ only after its check passes"#,
    ])
    // The key's own issue rides inside the invalid_key issue (zod v4), and the message is a ZodError's.
    let e = try #require(throws: ConfigError.self) { try ConfigLoader.parse(text: #"{"mcpServers":{"Bad":{"command":"/x"}}}"#) }
    #expect(e.jsName == "ZodError")
    let first = try #require(e.issues?.first?.object)
    #expect(first["code"] == "invalid_key" && first["origin"] == "record" && first["path"] == ["mcpServers", "Bad"])
    #expect(first["issues"]?.arrayValue?.first?["path"] == [])
  }

  @Test("answerSkills: off unless the config says true; anything but a boolean is refused; the raw key stays")
  func answerSkills() throws {
    #expect(Config.defaults.answerSkills == false)
    #expect(try ConfigLoader.parse(text: "{}").answerSkills == false)
    #expect(try ConfigLoader.parse(text: #"{"answerSkills":false}"#).answerSkills == false)
    let on = try ConfigLoader.parse(text: #"{"answerSkills":true}"#)
    #expect(on.answerSkills && on.json["answerSkills"] == true)
    for bad in [#""yes""#, "1", "null"] {
      let e = try #require(throws: ConfigError.self) { try ConfigLoader.parse(text: #"{"answerSkills":"# + bad + "}") }
      #expect(e.issues?.map(\.pathString) == ["answerSkills"] && e.issues?.first?.message.hasPrefix("Invalid input: expected boolean") == true, "\(bad)")
    }
  }

  @Test("the eligibility table: implemented ⊆ permitted; answer/reviewB/reviewVerify are Claude only forever")
  func eligibility() {
    for role in ModelRole.allCases {
      #expect(Set(RoleEligibility.implemented(role)).isSubset(of: RoleEligibility.permitted(role)), "\(role)")
      #expect(!RoleEligibility.allowed(role).isEmpty, "\(role)")
      #expect(RoleEligibility.allowed(role) == [RoleEligibility.backend(for: role)], "one backend runs \(role)")
    }
    for role in [ModelRole.answer, .reviewB, .reviewVerify] { #expect(RoleEligibility.permitted(role) == [.claude]) }
    #expect(RoleEligibility.implementedBackends == [.claude])
    #expect(Config.BackendID.allCases == [.claude, .codex, .agy])
  }

  @Test("risky paths: the TS groups plus backends, mcpServers, answerSkills and rex (실행), sessionMemory and hub (비공개 자료); a pack group joins by label")
  func risky() {
    let g = ConfigRisk.groups(pack: [RiskyPaths(group: "실행", paths: ["fake.block", "mcpServers"]), RiskyPaths(group: "새 그룹", paths: ["x"])])
    #expect(g.first { $0.group == "실행" }?.paths == ["review.agyBin", "review.repos", "repos", "backends", "mcpServers", "answerSkills", "rex", "fake.block"], "a path the group has already is not repeated")
    #expect(g.first { $0.group == "비공개 자료" }?.paths.suffix(4) == ["knowledge.teamAuthors", "review.agyFullCheckout", "sessionMemory", "hub"])
    #expect(g.first { $0.group == "비용" }.map { ["trigger.posterModel", "review.codeReviewLevel"].allSatisfy($0.paths.contains) } == true)
    #expect(ConfigRisk.isSafe("trigger.postMode", after: "shadow") && !ConfigRisk.isSafe("trigger.postMode", after: "live"))
    #expect(ConfigRisk.isSafe("trigger.markPosts", after: true) && !ConfigRisk.isSafe("trigger.markPosts", after: false) && !ConfigRisk.isSafe("trigger.dms", after: false))
    #expect(g.last?.group == "새 그룹")
  }
}

// Wave 0 of private/knowledge-hub: the hub block is Swift-only, off by default, validated like sessionMemory.
@Suite("config: hub block")
struct HubConfigTests {
  @Test("defaults: off, ~/SlackMe/knowledge, every source collected; a bad value is refused; the root expands ~/ only")
  func hub() throws {
    let d = Config.defaults.hub
    #expect(d.enabled == false && d.dir == "~/SlackMe/knowledge" && d.intervalMin == 30 && d.docsModel == "sonnet" && d.maxDocsPerRun == 3)
    #expect(d.collect == Config.Hub.Collect(memory: true, dualBrain: true, plans: true, notes: true))
    let c = try ConfigLoader.parse(text: #"{"hub":{"enabled":true,"dir":"~/K","collect":{"plans":false}}}"#)
    #expect(c.hub.enabled && c.hub.dir == "~/K" && c.hub.collect.plans == false && c.hub.collect.memory == true)
    #expect(HubLayout.root(c.hub, home: "/Users/x") == "/Users/x/K")
    var rel = Config.Hub()
    rel.dir = "K"
    #expect(HubLayout.root(rel, home: "/Users/x") == nil)
    #expect(throws: (any Error).self) { try ConfigLoader.parse(text: #"{"hub":{"intervalMin":0}}"#) }
    #expect(throws: (any Error).self) { try ConfigLoader.parse(text: #"{"hub":{"surprise":true}}"#) }
  }

  @Test("HubProjects: configured roots that exist, labelled like workProject; a root encoded twice keeps the first")
  func projects() throws {
    let c = try ConfigLoader.parse(text: #"{"knowledge":{"chatDecisions":{"projects":["~/a","~/gone","~/w/b","~/a/"]}}}"#)
    let ps = HubProjects.list(c, home: "/Users/x") { $0 != "/Users/x/gone" }
    #expect(ps.map(\.label) == ["a", "w-b"])
    #expect(ps.map(\.root) == ["/Users/x/a", "/Users/x/w/b"])
  }

  @Test("DocMeta round-trips and keeps unknown keys; DocsInbox ids are strict")
  func docMeta() {
    var m = DocMeta(id: "20261216-131500-abcdef", title: "T", kind: .meeting, project: "_team", date: "2026-12-16", addedAt: 1, sourceName: "a.md", sourceExt: "md", chars: 3)
    m.summaryFile = "_team/docs/2026-12-16-t.md"
    var j = m.json.objectValue!
    j["later"] = .string("x")
    let back = DocMeta(json: .object(j))
    #expect(back.title == "T" && back.kind == .meeting && back.summaryFile == m.summaryFile && back.json.objectValue?["later"] == .string("x"))
    #expect(DocsInbox.validID("20261216-131500-abcdef") && !DocsInbox.validID("../x") && !DocsInbox.validID("20261216-131500-ABCDEF"))
  }
}

@Suite("hub: the one location check")
struct HubLocationTests {
  func check(_ dir: String, real: ((String) -> String)? = nil) -> HubLayout.Check {
    var h = Config.Hub()
    h.dir = dir
    return HubLayout.check(h, home: "/Users/x", dataRoot: "/Users/x/botdata", projectRoots: ["~/proj-a", "/Users/x/work/op"], realPath: real ?? { $0 })
  }

  @Test("ok: a plain folder under home; warn: Dropbox; refuse: relative, spaces/globs, /, home and above, system, volumes, ~/.claude, data root, projects, symlinks")
  func verdicts() {
    #expect(check("~/SlackMe/knowledge") == .ok)
    #expect(check("/Users/x/notes/kb") == .ok)
    #expect(check("~/Dropbox/kb").usable && check("~/Dropbox/kb") != .ok)
    for bad in ["kb", "", "~/My KB", "~/kb*", "~/kb(1)", "/", "~", "/Users", "/Users/x/", "/System/kb", "/private/tmp/kb", "/tmp/kb",
                "/Volumes/USB/kb", "~/.claude/kb", "~/botdata/workspace/kb", "~/botdata/state", "~/proj-a/kb", "/Users/x/work", "/Users/x/work/op/docs"] {
      #expect(!check(bad).usable, "\(bad) should be refused")
    }
    #expect(!check("~/kb", real: { $0 == "/Users/x/kb" ? "/Volumes/other/kb" : $0 }).usable)
  }

  @Test("PLAN §10: standard home folders themselves, a cloud provider's root, case tricks and odd spaces are refused")
  func review() {
    for bad in ["~/Documents", "~/Desktop", "~/Downloads", "~/Library", "~/Pictures", "~/Dropbox", "~/Library/CloudStorage/GoogleDrive-a",
                "~/kb\u{3000}x", "~/kb\u{00A0}x", "~/kb\rx", "~/kb\u{FEFF}x", "~/kb\u{2028}x", "~/BotData/kb", "~/PROJ-A/kb", "/USERS/x"] {
      #expect(!check(bad).usable, "\(bad) should be refused")
    }
    #expect(check("~/Documents/kb") == .ok && check("~/Dropbox/kb").usable && check("~/Library/CloudStorage/GoogleDrive-a/kb").usable)
    #expect(!check("~/kb", real: { $0 == "/Users/x/kb" ? "/Users/x/KB" : $0 }).usable, "a case-corrected real path is not what was typed")
  }

  @Test("HubLayout.resolved: the longest existing part is resolved (links, /var → /private/var), the missing tail kept")
  func resolver() throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("hubres-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: tmp + "/target", withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: tmp) }
    try FileManager.default.createSymbolicLink(atPath: tmp + "/link", withDestinationPath: tmp + "/target")
    let real = HubLayout.resolved(tmp)
    #expect(real.hasPrefix("/private/") && HubLayout.resolved(tmp + "/nope/x") == real + "/nope/x")
    #expect(HubLayout.resolved(tmp + "/link/new/kb") == real + "/target/new/kb")
    var h = Config.Hub()
    h.dir = tmp + "/link/new/kb"
    #expect(!HubLayout.check(h, home: "/Users/x", dataRoot: "/Users/x/botdata", projectRoots: []).usable, "a link on the way is refused with the real resolver")
  }
}
