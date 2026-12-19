// Agent A: the claude argv (claude.ts buildClaudeArgs) and the review stage argv (review.ts agyArgs, codeReviewArgs,
// verifyArgs). Ports: core.test.ts "claude args" (2), hookcmd.test.ts codeReviewArgs (1). Vectors: llm-args, llm-review.
import Foundation
import SlackMeLLM
import SlackMeTesting
import Testing

private func strings(_ v: JSONValue?) -> [String] { (v?.arrayValue ?? []).compactMap(\.stringValue) }

private func after(_ args: [String], _ flag: String) -> [String] {
  guard let i = args.firstIndex(of: flag) else { return [] }
  return Array(args[(i + 1)...])
}

/// slackme-guard beside a bot binary under the code root (as the composition root will pass it).
private func guardBinary(_ paths: Paths) -> String {
  HookCommand.binary(besides: JSPath.join(paths.codeRoot, "swift", ".build", "debug", "slackme-bot"))
}

@Suite("LLM argv")
struct LLMArgsTests {
  // TS: core.test.ts "claude args: read-only tools, no MCP, secrets denied"
  @Test("claude args: read-only tools, no MCP, secrets denied")
  func readOnlyTools() {
    let args = ClaudeArgs.build(system: "s", model: "sonnet", tools: ClaudeArgs.readTools, bare: false)
    #expect(args.contains("--strict-mcp-config"))
    #expect(args.contains("dontAsk"))
    let dis = after(args, "--disallowedTools")
    for t in ["Bash", "Write", "Edit", "WebFetch"] { #expect(dis.contains(t)) }
    #expect(args.joined(separator: " ").contains("Read(./.env)"))
    let allowed = after(args, "--allowedTools")
    #expect(allowed.contains("Read(./repos/**)"))
    #expect(!allowed.contains("Read"), "unscoped Read would allow any absolute path")
    #expect(args[args.firstIndex(of: "--mcp-config")! + 1] == #"{"mcpServers":{}}"#)
  }

  // TS: core.test.ts "claude args: pack servers come only from a pack's config block (none here)"
  @Test("claude args: pack servers come only from a pack's config block (none here)")
  func packServers() throws {
    // Swift: the pack's servers come from its describe (computed from its config block); no pack → none.
    let args = ClaudeArgs.build(system: "s", model: "sonnet", tools: [.read], mcp: NoPack().info.mcp, bare: false)
    #expect(try JSONParser.parse(args[args.firstIndex(of: "--mcp-config")! + 1]) == ["mcpServers": .object(JSObject())], "no server without a configured block")
    let allowed = after(args, "--allowedTools")
    #expect(!allowed.contains { jsStartsWith($0, "Bash") || $0 == "Read" }, "still no shell, no unscoped read")
  }

  // TS: hookcmd.test.ts "hookcmd: every PreToolUse guard the bot hands to claude carries onFailure block"
  @Test("hookcmd: every PreToolUse guard the bot hands to claude carries onFailure block")
  func codeReviewGuard() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    var cfg = try root.config()
    cfg.review.claudeModel = "opus"
    let stages = ReviewStages(paths: root.paths, env: root.env(), config: cfg, guardBinary: guardBinary(root.paths))
    let args = try stages.spec(ReviewStageRequest(stage: .codeReview, prompt: "/code-review high x", model: "opus", timeout: .seconds(60), jobDir: root.base)).arguments
    let settings = try JSONParser.parse(args[args.firstIndex(of: "--settings")! + 1])
    let entries = (settings["hooks"]?["PreToolUse"]?.arrayValue ?? []).flatMap { $0["hooks"]?.arrayValue ?? [] }
    #expect(!entries.isEmpty)
    for e in entries { #expect(e["onFailure"]?.stringValue == "block") }
    let parsed = HookCommand.parse(entries.first?["command"]?.stringValue ?? "")
    #expect(parsed?.sub == .reviewBash && parsed?.binary == guardBinary(root.paths) && parsed?.dataRoot == root.paths.dataRoot)
  }

  @Test("buildClaudeArgs equals TS for every option and both auth tails (vectors llm-args)")
  func claudeArgsVectors() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let backend = ClaudeBackend()
    var viaInvocation = 0
    let bad = Vectors.check(try Vectors.load("llm-args"), fn: "buildClaudeArgs") { v in
      let mcp: MCPBundle? = v["mcp"].flatMap { m in
        m.isNull ? nil : MCPBundle(servers: m["servers"]?.objectValue ?? JSObject(), allowedTools: strings(m["allowedTools"]))
      }
      let tools = strings(v["tools"]).map { ClaudeArgs.Tool(rawValue: $0)! }
      let effort = v["effort"]?.stringValue.flatMap(Effort.init(rawValue:))
      let key = v["apiKey"]?.stringValue
      let system = v["system"]?.stringValue ?? ""
      let model = v["model"]?.stringValue ?? ""
      let args = ClaudeArgs.build(system: system, model: model, effort: effort, tools: tools, mcp: mcp, bare: ClaudeArgs.bare(BotEnv(key.map { ["ANTHROPIC_API_KEY": $0] } ?? [:])))
      // The runs RoleRouter builds (all three read tools, or none) give the same argv through ClaudeBackend.
      if tools == ClaudeArgs.readTools || tools.isEmpty {
        let inv = Invocation(
          system: system, prompt: "p", model: model, effort: effort, timeout: .seconds(60), cwd: root.base,
          access: tools.isEmpty ? .none : .readOnly(root: root.base, scopes: ClaudeArgs.readScopes), mcp: mcp,
          env: ChildEnv(key.map { ["ANTHROPIC_API_KEY": $0] } ?? [:]))
        if try backend.arguments(inv) != args { throw BotError("ClaudeBackend.arguments differs from ClaudeArgs.build") }
        viaInvocation += 1
      }
      return .strings(Vectors.normalizeArgv(args, paths: root.paths))
    }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")
    #expect(viaInvocation > 10)
  }

  @Test("--json-schema (Swift only) comes last, so a run without one is exactly today's argv")
  func jsonSchemaLast() throws {
    let schema: JSONValue = ["type": "object", "properties": ["title": ["type": "string"]], "required": ["title"]]
    let plain = ClaudeArgs.build(system: "s", model: "sonnet", tools: [], bare: false)
    let with = ClaudeArgs.build(system: "s", model: "sonnet", tools: [], bare: false, schema: schema)
    #expect(with == plain + ["--json-schema", #"{"type":"object","properties":{"title":{"type":"string"}},"required":["title"]}"#])
  }

  @Test("skills (Swift only): Skill leaves the denied list and joins the allowed one, side-effect tools are denied too; a tool-less or --bare run never gets it")
  func skills() throws {
    let mcp = MCPBundle(servers: ["fake-chain": ["command": "/opt/fake/chain", "args": []]], allowedTools: ["mcp__fake-chain__chain_info"])
    let plain = ClaudeArgs.build(system: "s", model: "opus", tools: ClaudeArgs.readTools, mcp: mcp, bare: false)
    let with = ClaudeArgs.build(system: "s", model: "opus", tools: ClaudeArgs.readTools, mcp: mcp, bare: false, skills: true)
    #expect(ClaudeArgs.build(system: "s", model: "opus", tools: ClaudeArgs.readTools, mcp: mcp, bare: false, skills: false) == plain, "off: today's argv")
    let denied = { (a: [String]) in after(a, "--disallowedTools").prefix { !$0.hasPrefix("--") } }
    #expect(Array(denied(plain)) == ClaudeArgs.deniedTools)
    #expect(Array(denied(with)) == ClaudeArgs.deniedTools.filter { $0 != "Skill" } + ClaudeArgs.skillRunDenied)
    let allowed = Array(after(with, "--allowedTools").prefix { !$0.hasPrefix("--") })
    #expect(allowed == Array(after(plain, "--allowedTools").prefix { !$0.hasPrefix("--") }) + ["Skill"], "after the MCP tools")
    #expect(allowed.suffix(2) == ["mcp__fake-chain__chain_info", "Skill"])
    #expect(with.suffix(2) == ["--setting-sources", "project"], "project settings: where the workspace's skills come from")
    // Everything outside the two lists is the same.
    #expect(with.prefix { $0 != "--disallowedTools" } == plain.prefix { $0 != "--disallowedTools" })
    for (tools, bare) in [([ClaudeArgs.Tool](), false), ([], true), (ClaudeArgs.readTools, true)] {
      #expect(
        ClaudeArgs.build(system: "s", model: "haiku", tools: tools, mcp: mcp, bare: bare, skills: true) == ClaudeArgs.build(system: "s", model: "haiku", tools: tools, mcp: mcp, bare: bare),
        "tool-less or --bare: never skills")
    }
    #expect(!ClaudeArgs.skillRunDenied.contains { ["Read", "Grep", "Glob", "Skill", "ToolSearch"].contains($0) || ClaudeArgs.deniedTools.contains($0) })
  }

  @Test("a pack server's approval tools are denied by name in the run that gets the server; none → today's argv")
  func mcpDenied() {
    let mcp = MCPBundle(servers: ["fake-ops": ["command": "/opt/fake/ops", "args": []]], allowedTools: ["mcp__fake-ops__ops_status"])
    var mixed = mcp
    mixed.deniedTools = ["mcp__fake-ops__ops_restart"]
    let plain = ClaudeArgs.build(system: "s", model: "opus", tools: ClaudeArgs.readTools, mcp: mcp, bare: false)
    let with = ClaudeArgs.build(system: "s", model: "opus", tools: ClaudeArgs.readTools, mcp: mixed, bare: false)
    #expect(Array(after(with, "--disallowedTools").prefix { !$0.hasPrefix("--") }) == ClaudeArgs.deniedTools + ["mcp__fake-ops__ops_restart"])
    #expect(with.filter { $0 != "mcp__fake-ops__ops_restart" } == plain)
  }

  @Test("project skills: a workspace/.claude/skills/<name>/SKILL.md, asked per run (a folder without SKILL.md, a dot folder or a file do not count)")
  func projectSkills() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let skills = JSPath.join(root.paths.workspace, ".claude", "skills")
    #expect(!ClaudeArgs.hasProjectSkills(workspace: root.paths.workspace))
    try FS.mkdirp(JSPath.join(skills, "empty"))
    try FS.mkdirp(JSPath.join(skills, ".hidden"))
    try FS.writeFile(JSPath.join(skills, ".hidden", "SKILL.md"), "x")
    try FS.writeFile(JSPath.join(skills, "SKILL.md"), "x")
    #expect(!ClaudeArgs.hasProjectSkills(workspace: root.paths.workspace))
    try FS.mkdirp(JSPath.join(skills, "fake-skill"))
    try FS.writeFile(JSPath.join(skills, "fake-skill", "SKILL.md"), "---\nname: fake-skill\ndescription: invented\n---\n")
    #expect(ClaudeArgs.hasProjectSkills(workspace: root.paths.workspace))
  }

  @Test("stage argv through ReviewStages equals TS agyArgs / codeReviewArgs / verifyArgs (vectors llm-review)")
  func reviewArgsVectors() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let p = root.paths
    let stages = ReviewStages(paths: p, env: root.env(), config: try root.config(), guardBinary: guardBinary(p))
    func materialize(_ s: String) -> String {
      jsSplit(jsSplit(jsSplit(s, "{state}").joined(separator: p.stateDir), "{data}").joined(separator: p.dataRoot), "{code}").joined(separator: p.codeRoot)
    }
    var seen: Set<String> = []
    let bad = Vectors.check(try Vectors.load("llm-review")) { v in
      seen.insert(v.fn)
      let model = v["model"]?.stringValue ?? ""
      let request: ReviewStageRequest
      switch v.fn {
      case "agyArgs":
        let dir = v["addDir"].flatMap(\.stringValue).map(materialize)
        request = ReviewStageRequest(
          stage: .adversarial, prompt: v["prompt"]?.stringValue ?? "", model: model, timeout: .seconds(Int(jsToNumber(v["timeoutSec"]))), jobDir: root.base,
          extraDirs: dir.map { [$0] } ?? [])
      case "codeReviewArgs":
        request = ReviewStageRequest(stage: .codeReview, prompt: v["prompt"]?.stringValue ?? "", model: model, timeout: .seconds(60), jobDir: root.base)
      case "verifyArgs":
        request = ReviewStageRequest(stage: .verify, prompt: "x", system: v["system"]?.stringValue ?? "", model: model, timeout: .seconds(60), jobDir: root.base)
      default:
        throw BotError("unknown fn \(v.fn)")
      }
      return .strings(Vectors.normalizeArgv(try stages.spec(request).arguments, paths: p))
    }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")
    #expect(seen == ["agyArgs", "codeReviewArgs", "verifyArgs"])
  }
}
