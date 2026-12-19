// PRIVATE parity, after the move to LocalPack (private/mcp-skills/DESIGN.md D2, D5). The owner's prompts, rendered by
// Swift with LocalPack on the owner's config/wording.json and the owner's mcpServers, against the TS bot's bytes in
// test/golden/pack-parity.json (private; rendered by the old Node pack on the owner's config of then):
//   - every tool-less prompt (route, extract, verify, distill, scope, digest) and both refusals: byte-identical;
//   - the answer prompt: different ONLY in the five slots wording.json rewrote for MCP + skills (doIt, systemDoes,
//     capabilities, actions, actionShapes) — with those five put back to the golden's text it is byte-identical;
//   - the wording flags as the old pack computed them for that config.
// Skipped in a tree without the golden, the wording file or the owner's config (the public one). No server is started
// (the read servers have no approval tools; the tx server's command is absent in the scratch HOME). On a mismatch only
// names, lengths, offsets and hashes are reported — never the private text.
import Foundation
import SlackMePack
import SlackMeTesting
import Testing

/// Equal, or where they part (UTF-16 offset) and their sha256s — no content.
private func same(_ a: String, _ b: String) -> String? {
  if a == b { return nil }
  let x = Array(a.utf16)
  let y = Array(b.utf16)
  var i = 0
  while i < min(x.count, y.count), x[i] == y[i] { i += 1 }
  return "differ at UTF-16 offset \(i) (lengths \(x.count) / \(y.count); sha256 \(sha256Hex(a).prefix(12)) / \(sha256Hex(b).prefix(12)))"
}

@Suite("private wording parity")
struct PrivatePackParityTests {
  static let golden = JSPath.join(TestRepo.root, "test", "golden", "pack-parity.json")
  static let wording = JSPath.join(TestRepo.root, "config", "wording.json")
  /// The owner's config, found as the bot finds a data root's (Paths.configNames).
  static let ownerConfig = Paths(codeRoot: TestRepo.root, dataRoot: TestRepo.root).configFile
  static var available: Bool { FS.exists(golden) && FS.exists(wording) && FS.exists(ownerConfig) }
  /// The slots wording.json rewrote for MCP + skills: the answer prompt may differ only there.
  static let rewritten: Set<String> = ["doIt", "systemDoes", "capabilities", "actions", "actionShapes"]

  @Test("the owner's wording through LocalPack: tool-less prompts byte-identical to TS; the answer prompt differs only in the 5 rewritten slots")
  func prompts() async throws {
    guard Self.available else { return }  // the public tree
    let g = try JSONParser.parse(try FS.readText(Self.golden))
    let owner = try JSONParser.parse(try FS.readText(Self.ownerConfig))
    let servers = try #require(owner["mcpServers"]?.objectValue, "the owner's config has no mcpServers")
    let base = try TempDataRoot.makeTempDir("slackme-private-wording-")
    defer { FS.rm(base, recursive: true) }
    let data = JSPath.join(base, "data")
    let home = JSPath.join(base, "home")
    try FS.mkdirp(JSPath.join(data, "config"), mode: 0o700)
    try FS.mkdirp(home)
    // The golden's config (what the TS bot rendered with) plus the owner's mcpServers; the wording file as installed.
    let configText = try #require(g["configText"]?.stringValue)
    var cfgObject = try #require(try JSONParser.parse(configText).objectValue)
    cfgObject["mcpServers"] = .object(servers)
    let configFile = JSPath.join(data, "config", try #require(g["configName"]?.stringValue))
    try FS.writeFile(configFile, JSONWriter.stringify(.object(cfgObject), indent: 2), mode: 0o600)
    try FS.writeFile(JSPath.join(data, "config", "wording.json"), try FS.readText(Self.wording))
    // The read servers' commands exist in this HOME (as executables that are never run); the approval server's does
    // not — the golden was made without its key, so the flag that server turns on was off.
    let cfg0 = try ConfigLoader.load(file: configFile)
    for s in cfg0.mcpServers where s.approvalTools.isEmpty {
      let exe = expandHome(s.command, home: home)
      #expect(jsStartsWith(exe, home), "\(s.id): a command under ~/ (the scratch HOME), not the real one")
      try FS.mkdirp(JSPath.dirname(exe))
      try FS.writeFile(exe, "#!/bin/sh\nexit 1\n", mode: 0o755)
    }
    let paths = Paths(codeRoot: TestRepo.root, dataRoot: data, stateDir: JSPath.join(base, "state"))
    let env = BotEnv.load(paths: paths, base: ["PATH": "/usr/bin:/bin", "HOME": home])
    let pack = await LocalPack.load(cfg: cfg0, paths: paths, env: env, home: home, log: { _ in })
    // (The approval server's command is absent here, so nothing is started and its flag is off, as in the golden.)
    let i = try #require(pack as? LocalPack).info
    #expect(i.configError == nil, "the owner's wording.json loads")

    let d = try #require(g["describe"])
    func pairs(_ v: JSONValue?) -> [(String, String)] { (v?.arrayValue ?? []).map { ($0.arrayValue?.first?.stringValue ?? "", $0.arrayValue?.last?.stringValue ?? "") } }
    func strings(_ v: JSONValue?) -> [String] { (v?.arrayValue ?? []).compactMap(\.stringValue) }
    // Plain Bools, so a failure prints the field's name and sizes only, never the owner's values.
    func check(_ field: String, _ equal: Bool, _ sizes: (Int, Int) = (0, 0)) {
      #expect(equal, "\(field) differs (Swift \(sizes.0) / golden \(sizes.1) items)")
    }
    let oldSlots = pairs(d["slots"])
    check("slot keys and order", i.slots.map(\.key) == oldSlots.map(\.0), (i.slots.count, oldSlots.count))
    let changed = Set(zip(i.slots, oldSlots).filter { $0.0.text != $0.1.1 }.map(\.0.key))
    check("the slots that changed are exactly the five rewritten ones", changed == Self.rewritten, (changed.count, Self.rewritten.count))
    let oldTexts = pairs(d["texts"])
    check("texts", i.texts.map { [$0.key, $0.text] } == oldTexts.map { [$0.0, $0.1] }, (i.texts.count, oldTexts.count))
    let oldFlags = (d["flags"]?.objectValue ?? JSObject()).reduce(into: [String: Bool]()) { $0[$1.key] = $1.value.boolValue }
    let named = i.flags.filter { $0.key != "actions" }
    check("wording flags as the old pack computed them", named == oldFlags.filter { $0.key != "actions" }, (named.count, oldFlags.count - 1))
    check("flagsNone: every flag off", i.flagsNone.allSatisfy { !$0.value } && Set(i.flagsNone.keys) == Set(i.flags.keys))
    // What is new by design: `actions` follows the config's approval tools (the old pack: its key); the secret names
    // are the approval server's secretEnv (stripped from every other child and read as secrets); the read tools are
    // the config's (the golden's and possibly more).
    check("actions: a server has approval tools", i.flags["actions"] == true)
    check("the old secret files are still secret", Set(strings(d["secretFileEnvs"])).isSubset(of: Set(i.secretFileEnvs)))
    check("read tools: the golden's are all there", Set(strings(d["mcp"]?["allowedTools"])).isSubset(of: Set(i.mcp.allowedTools)))

    // The owner's prompts. TS rendered them at load (persona()) with the old pack's describe.
    let ctx = PersonaContext(cfg: cfg0, env: env, pack: i)
    let p = try #require(g["prompts"])
    let toolless: [(String, String)] = [
      ("route", PromptTemplates.route), ("extract", PromptTemplates.extract), ("verify", PromptTemplates.verify),
      ("distill", PromptTemplates.distill), ("scope", PromptTemplates.scope), ("digest", PromptTemplates.digest),
    ]
    for (name, template) in toolless {
      let want = try #require(p[name]?.stringValue, "\(name) missing from the golden")
      let why = same(try ctx.render(template), want)
      #expect(why == nil, "\(name): \(why ?? "")")
    }
    #expect(same(ctx.refusalPersonal, p["refusalPersonal"]?.stringValue ?? "") == nil, "refusalPersonal")
    #expect(same(ctx.refusalOffTopic, p["refusalOffTopic"]?.stringValue ?? "") == nil, "refusalOffTopic")

    // The answer prompt: the new wording changes it; with the five slots put back it is the TS bot's, byte for byte.
    let goldenAnswer = try #require(p["answerSystem"]?.stringValue)
    #expect(same(try ctx.render(PromptTemplates.answerSystem), goldenAnswer) != nil, "the rewritten slots show in the answer prompt")
    var back = i
    back.slots = i.slots.map { s in Self.rewritten.contains(s.key) ? (key: s.key, text: oldSlots.first { $0.0 == s.key }?.1 ?? "") : s }
    let restored = PersonaContext(cfg: cfg0, env: env, pack: back)
    let why = same(try restored.render(PromptTemplates.answerSystem), goldenAnswer)
    #expect(why == nil, "answerSystem with the five slots restored: \(why ?? "")")

    // The owner's live combination (every server's command present, so every wording flag on) renders too, and leaves
    // no template marker behind (the golden has none either).
    for s in cfg0.mcpServers where !s.approvalTools.isEmpty {
      let exe = expandHome(s.command, home: home)
      #expect(jsStartsWith(exe, home))
      try FS.mkdirp(JSPath.dirname(exe))
      try FS.writeFile(exe, "#!/bin/sh\nexit 1\n", mode: 0o755)
    }
    // Its key file too (an invented one; only its presence counts).
    var vars = env.vars
    for s in cfg0.mcpServers {
      guard let name = s.secretEnv.first else { continue }
      let key = JSPath.join(base, "\(name).fake")
      try FS.writeFile(key, "invented\n", mode: 0o600)
      vars[name] = key
    }
    let all = LocalPack.describe(servers: cfg0.mcpServers, wording: Wording.load(paths), home: home, env: BotEnv(vars))
    check("every wording flag on", all.flags.allSatisfy { $0.value })
    let marker = JSRegex(#"\{\{[#/>]?\w+\}\}"#)
    let live = try PersonaContext(cfg: cfg0, env: env, pack: all).render(PromptTemplates.answerSystem)
    #expect(!marker.test(goldenAnswer) && !marker.test(live), "no {{…}} left in the answer prompt")
    for (name, template) in toolless { #expect(!marker.test(try PersonaContext(cfg: cfg0, env: env, pack: all).render(template)), "\(name)") }
  }
}
