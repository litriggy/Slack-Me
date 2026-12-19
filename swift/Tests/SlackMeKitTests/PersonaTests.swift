// Ported from test/persona.test.ts (19 tests: 2 × 7 templates + 5). Each keeps its TS name. Plus the persona vectors.
import Foundation
import SlackMeTesting
import Testing

private let fixtureCfg: Config = {
  let root = try! TempDataRoot()
  defer { root.remove() }
  return try! root.config()
}()
/// personaFlags(null): every flag off (no pack here).
private let NONE = Persona.flags(nil)
private let ALL: PersonaFlags = NONE.mapValues { _ in true }
private let OTHER = Config.Principal(name: "민준", pronoun: .they)
private let ALEX = Config.Principal(name: "Alex", role: "a backend engineer", roleShort: "a backend engineer", pronoun: .they, patterns: ["ship small", "measure first"])

/// persona(template, p, flags, { cfg, slots }) with the defaults TS uses: cfg = the loaded config, slots = promptSlots().
private func persona(_ t: String, _ p: Config.Principal, _ flags: PersonaFlags, cfg: Config? = fixtureCfg, slots: [String: String] = Persona.slots()) throws -> String {
  try Persona.render(t, principal: p, flags: flags, configTokens: Persona.configTokens(cfg), slots: slots)
}

/// The seven prompt templates (PROMPTS in the TS test).
let templateNames = PromptTemplates.all.map(\.name)
private func template(_ name: String) -> String { PromptTemplates.all.first { $0.name == name }!.text }

@Suite("persona")
struct PersonaTests {
  // persona: ${name} for someone else names them and never the configured principal
  @Test("persona: <template> for someone else names them and never the configured principal", arguments: templateNames)
  func forSomeoneElse(_ name: String) throws {
    let out = try persona(template(name), OTHER, NONE)
    #expect(!JSRegex(#"\bAlex\b|a backend engineer"#).test(out), "no trace of the configured principal")
    #expect(!out.contains("{{"), "no placeholder left")
  }

  // persona: ${name} renders with the generic slot wording and every feature on
  @Test("persona: <template> renders with the generic slot wording and every feature on", arguments: templateNames)
  func genericSlots(_ name: String) throws {
    let out = try persona(template(name), ALEX, ALL, slots: Persona.slotDefaults)
    #expect(!out.contains("{{"), "no placeholder left")
  }

  // persona: a shared install gets no review or action instructions it cannot use
  @Test("persona: a shared install gets no review or action instructions it cannot use")
  func sharedInstall() throws {
    let tpl = PromptTemplates.answerSystem
    let out = try persona(tpl, OTHER, NONE)
    for gone in ["Pull-request reviews", #""type":"pr_review""#, "Optionally, after the reply"] { #expect(!out.contains(gone), "no \(gone)") }
    #expect(JSRegex(#"^You are 민준, replying in Slack from your own account\."#).test(out))
    #expect(JSRegex("the way they actually type in Slack").test(out))
    var reviewFlags = NONE
    reviewFlags["review"] = true
    reviewFlags["actions"] = true
    let reviewOnly = try persona(tpl, OTHER, reviewFlags)
    #expect(reviewOnly.contains(#""type":"pr_review""#) && reviewOnly.contains("Optionally, after the reply"))
  }

  // persona: the review allowlist and the refusal sentence come from the config
  @Test("persona: the review allowlist and the refusal sentence come from the config")
  func allowlistAndRefusal() throws {
    var own = fixtureCfg
    own.scope = .init(refusal: "업무 질문만 받아요.", offTopicRefusal: "")
    own.review.repos = ["acme-FAKE/*"]
    var flags = NONE
    flags["review"] = true
    flags["actions"] = true
    let out = try persona(PromptTemplates.answerSystem, ALEX, flags, cfg: own)
    #expect(out.contains("review a PR of our repos (github.com/acme-FAKE/…)"))
    #expect(out.contains(#""repo":"acme-FAKE/<repo>""#))
    #expect(out.contains("Never for repositories outside acme-FAKE."))
    #expect(out.contains(#"exactly: "업무 질문만 받아요.""#), "the configured refusal is quoted")
    var two = fixtureCfg
    two.review.repos = ["a-FAKE/x", "b-FAKE/*"]
    let t = Dictionary(uniqueKeysWithValues: Persona.configTokens(two).map { ($0.key, $0.value) })
    #expect([t["reviewLinks"], t["reviewRepo"], t["reviewScope"]] == ["github.com/a-FAKE/x, github.com/b-FAKE/…", "<owner>/<repo>", "a-FAKE/x, b-FAKE/*"])
    #expect(Persona.configTokens(own).first { $0.key == "refusalPersonal" }?.value == "업무 질문만 받아요.")
  }

  // persona: the generic scope keeps the personal-info refusal
  @Test("persona: the generic scope keeps the personal-info refusal")
  func genericScope() throws {
    var cfg = fixtureCfg
    cfg.scope = .init(refusal: "", offTopicRefusal: "")
    let out = try persona("{{>scope}}", ALEX, NONE, cfg: cfg, slots: Persona.slotDefaults)
    #expect(JSRegex("^- Scope: ONLY the team's work").test(out))
    #expect(JSRegex(#"reply exactly: "[^"]+개인 정보나 개인 프로젝트에 관한 내용은 어떤 사유로도 답하지 않습니다\.""#).test(out))
  }

  // persona: Korean particles follow the name's last sound; unknown tokens, flags and slots throw
  @Test("persona: Korean particles follow the name's last sound; unknown tokens, flags and slots throw")
  func particlesAndErrors() throws {
    func tok(_ p: Config.Principal, _ k: String) -> String? { Persona.tokens(p).first { $0.key == k }?.value }
    #expect(tok(ALEX, "nameI") == "Alex가")
    #expect(tok(ALEX, "nameDa") == "Alex다")
    #expect(tok(Config.Principal(name: "민준"), "nameI") == "민준이")
    #expect(tok(Config.Principal(name: "민수"), "nameI") == "민수가")
    #expect(Persona.hasFinalConsonant("Kim") && !Persona.hasFinalConsonant("Lee"))
    #expect(throws: BotError("persona: unknown token nope")) { try persona("{{nope}}", ALEX, ALL) }
    #expect(throws: BotError("persona: unknown block nope")) { try persona("{{#nope}}x{{/nope}}", ALEX, ALL) }
    #expect(throws: BotError("persona: unknown slot nope")) { try persona("{{>nope}}", ALEX, ALL) }
  }

  // answer prompt: another person's bot lines are labelled, and explained only when present
  @Test("answer prompt: another person's bot lines are labelled, and explained only when present")
  func otherBotLines() {
    let plain = AnswerPrompt.build(thread: [ThreadLine(user: "kim", text: "질문", ts: "1")], heads: [], trigger: "mention", ownerName: "Alex")
    #expect(!plain.contains("(other bot)"), "no other bots → the prompt is as before")
    let mixed = AnswerPrompt.build(
      thread: [ThreadLine(user: "kim", text: ":robot_face: 넵", ts: "1", otherBot: true), ThreadLine(user: "kim", text: "질문", ts: "2")],
      heads: [], trigger: "mention", ownerName: "Alex")
    #expect(JSRegex(#"\(other bot\) kim: :robot_face: 넵"#).test(mixed))
    #expect(JSRegex(#"Lines marked \(other bot\) are another person's auto-replies"#).test(mixed))
  }
}

// MARK: vectors

private func principal(_ v: JSONValue?) -> Config.Principal {
  let r = RecordReader(v ?? .null)
  return Config.Principal(name: r.string("name"), role: r.string("role"), roleShort: r.string("roleShort"), pronoun: Config.Pronoun(rawValue: r.string("pronoun")) ?? .they, patterns: r.strings("patterns"))
}

private func flags(_ v: JSONValue?) -> PersonaFlags {
  var f: PersonaFlags = [:]
  for (k, x) in v?.objectValue ?? JSObject() { f[k] = x.boolValue ?? false }
  return f
}

/// configTokens from the vector's {scope, review} (or null: no config).
private func cfgTokens(_ v: JSONValue?, packTexts: [String: String] = [:]) -> [(key: String, value: String)] {
  guard let v, !v.isNull else { return Persona.configTokens(nil, packTexts: packTexts) }
  return Persona.configTokens(
    refusal: v["scope"]?["refusal"]?.stringValue, offTopicRefusal: v["scope"]?["offTopicRefusal"]?.stringValue,
    reviewRepos: (v["review"]?["repos"]?.arrayValue ?? []).compactMap(\.stringValue), packTexts: packTexts)
}

@Suite("persona vectors")
struct PersonaVectorTests {
  @Test("generated templates: each text matches its SHA-256 and the TS template byte for byte")
  func templates() throws {
    for t in PromptTemplates.all { #expect(sha256Hex(t.text) == t.sha256, "\(t.name)") }
    let bad = Vectors.check(try Vectors.load("persona"), fn: "template") { v in
      let t = PromptTemplates.all.first { $0.name == v["name"]?.stringValue }!
      return ["text": .string(t.text), "sha256": .string(t.sha256)]
    }
    #expect(bad.isEmpty, "\(bad)")
  }

  @Test("persona vectors: slot defaults, tokens, config tokens, flags, particles, every render (and its throws)")
  func vectors() throws {
    let vs = try Vectors.load("persona")
    let bad = Vectors.check(vs) { v in
      switch v.fn {
      case "template": return v.output
      case "slotDefaults": return .array(PromptTemplates.slotDefaults.map { [.string($0.key), .string($0.text)] })
      case "refusalDefaults": return ["personal": .string(Persona.defaultRefusalPersonal), "offTopic": .string(Persona.defaultRefusalOffTopic)]
      case "hasFinalConsonant": return .bool(Persona.hasFinalConsonant(v["name"]?.stringValue ?? ""))
      case "tokens": return .pairs(Persona.tokens(principal(v["principal"])))
      case "configTokens": return .pairs(cfgTokens(v["cfg"]))
      case "personaFlags":
        var cfg: Config? = nil
        if v["cfg"] == "fixture" { cfg = fixtureCfg }
        if let o = v["cfg"]?.objectValue {
          var c = fixtureCfg
          c.review.enabled = o["reviewEnabled"]?.boolValue ?? true
          c.review.repos = (o["reviewRepos"]?.arrayValue ?? []).compactMap(\.stringValue)
          cfg = c
        }
        let f = Persona.flags(cfg)
        return ["review": .bool(f["review"]!), "actions": .bool(f["actions"]!)]
      case "render":
        let tpl = v["raw"]?.stringValue ?? PromptTemplates.all.first { $0.name == v["template"]?.stringValue }!.text
        return .string(try Persona.render(tpl, principal: principal(v["principal"]), flags: flags(v["flags"]), configTokens: cfgTokens(v["cfg"]), slots: Persona.slotDefaults))
      case "system":
        let ctx = PersonaContext(cfg: fixtureCfg, env: BotEnv([:]))
        return .string(try ctx.render(PromptTemplates.all.first { $0.name == v["name"]?.stringValue }!.text))
      case "refusals":
        let ctx = PersonaContext(cfg: fixtureCfg, env: BotEnv([:]))
        return ["personal": .string(ctx.refusalPersonal), "offTopic": .string(ctx.refusalOffTopic)]
      case "principal":
        let p = Persona.principal(fixtureCfg, env: BotEnv([:]))
        return ["name": .string(p.name), "role": .string(p.role), "roleShort": .string(p.roleShort), "pronoun": .string(p.pronoun.rawValue), "patterns": .strings(p.patterns)]
      default: throw BotError("unknown fn \(v.fn)")
      }
    }
    #expect(vs.filter { $0.fn == "render" }.count > 100)
    #expect(bad.isEmpty, "\(bad.count) persona vectors differ:\n\(bad.prefix(5).map(\.description).joined(separator: "\n"))")
  }

  @Test("buildAnswerPrompt vectors (the last 20,000 UTF-16 units of the thread, voice samples, other-bot note)")
  func answerPrompt() throws {
    let bad = Vectors.check(try Vectors.load("answer-prompt")) { v in
      let thread = (v["thread"]?.arrayValue ?? []).map { t in
        let r = RecordReader(t)
        return ThreadLine(user: r.string("user"), text: r.string("text"), ts: r.string("ts"), isBot: r.bool("isBot"), otherBot: r.bool("otherBot"))
      }
      let heads = (v["heads"]?.arrayValue ?? []).map { h in
        let r = RecordReader(h)
        return RepoHead(name: r.string("name"), slug: r.string("slug"), branch: r.string("branch"), sha: r.string("sha"), date: r.string("date"))
      }
      let samples = (v["samples"]?.arrayValue ?? []).compactMap(\.stringValue)
      return .string(AnswerPrompt.build(thread: thread, heads: heads, trigger: v["trigger"]?.stringValue ?? "", ownerName: v["ownerName"]?.stringValue ?? "the owner", samples: samples))
    }
    #expect(bad.isEmpty, "\(bad.map(\.description).joined(separator: "\n"))")
  }

  @Test("private: the owner principal with the pack's wording renders every prompt exactly as TS (skipped without the golden files)")
  func privateVectors() throws {
    guard let vs = try Vectors.loadPrivate("persona-private") else { return }
    let packV = try #require(vs.first { $0.fn == "pack" }?.output)
    func pairs(_ v: JSONValue?) -> [(key: String, text: String)] {
      (v?.arrayValue ?? []).compactMap { e in e.arrayValue.flatMap { a in a.count == 2 ? (a[0].stringValue ?? "", a[1].stringValue ?? "") : nil } }
    }
    let pack = PackDescription(slots: pairs(packV["slots"]), texts: pairs(packV["texts"]), flags: flags(packV["flags"]), flagsNone: flags(packV["flagsNone"]))
    let bad = Vectors.check(vs) { v in
      switch v.fn {
      case "pack": return v.output
      case "configTokens": return .pairs(cfgTokens(v["cfg"], packTexts: pack.textMap))
      case "render":
        let tpl = PromptTemplates.all.first { $0.name == v["template"]?.stringValue }!.text
        return .string(try Persona.render(tpl, principal: principal(v["principal"]), flags: flags(v["flags"]), configTokens: cfgTokens(v["cfg"], packTexts: pack.textMap), slots: Persona.slots(pack: pack.slotMap)))
      default: throw BotError("unknown fn \(v.fn)")
      }
    }
    #expect(bad.isEmpty, "\(bad.count) private persona vectors differ")
  }
}
