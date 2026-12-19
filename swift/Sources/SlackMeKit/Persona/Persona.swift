/// persona.ts: who the bot speaks as, for prompts and fixed texts. Templates use, filled in this order:
///   {{>slot}}                    a named passage: the pack's wording, else PromptTemplates.slotDefaults
///   {{#flag}}…{{/flag}}          kept only when that feature is on (review, actions, + every flag a pack adds)
///   {{token}}                    principal tokens (name, NAME, role, he/him/his…, nameI, patternsSentence…) and
///                                config tokens (refusalPersonal, refusalOffTopic, reviewLinks, reviewRepo, reviewScope)
/// An unknown slot, flag or token throws ("persona: unknown token x"). Values are inserted literally.
public typealias PersonaFlags = [String: Bool]

public enum Persona {
  public static let defaultRefusalPersonal = "이 봇은 업무 질문에만 답합니다. 개인 정보나 개인 프로젝트에 관한 내용은 어떤 사유로도 답하지 않습니다."
  public static let defaultRefusalOffTopic = "이 봇은 업무 관련 질문에만 답합니다."

  /// SLOT_DEFAULTS by key.
  public static let slotDefaults: [String: String] = Dictionary(uniqueKeysWithValues: PromptTemplates.slotDefaults.map { ($0.key, $0.text) })

  private struct Forms {
    let he, him, his, himself, hes, s: String
  }

  private static func forms(_ p: Config.Pronoun) -> Forms {
    switch p {
    case .he: Forms(he: "he", him: "him", his: "his", himself: "himself", hes: "he's", s: "s")
    case .she: Forms(he: "she", him: "her", his: "her", himself: "herself", hes: "she's", s: "s")
    case .they: Forms(he: "they", him: "them", his: "their", himself: "themselves", hes: "they're", s: "")
    }
  }

  /// `principal()`: the configured principal with the name filled in (APPROVER_NAME, else "the owner").
  public static func principal(_ cfg: Config?, env: BotEnv) -> Config.Principal {
    var p = cfg?.principal ?? Config.Principal()
    let fromEnv = jsTrim(env["APPROVER_NAME"] ?? "")
    let name = jsTrim(p.name)
    p.name = !name.isEmpty ? name : (!fromEnv.isEmpty ? fromEnv : "the owner")
    return p
  }

  /// `personaFlags(cfg)`: the pack's flags (`packFlags`: describe's `flags` with a config, `flagsNone` without), then
  /// review (enabled with repos) and actions (review, or a pack's own `actions` flag).
  public static func flags(_ cfg: Config?, packFlags: PersonaFlags = [:]) -> PersonaFlags {
    var f = packFlags
    let review = cfg.map { $0.review.enabled && !$0.review.repos.isEmpty } ?? false
    f["review"] = review
    f["actions"] = review || (packFlags["actions"] ?? false)
    return f
  }

  /// `promptSlots()`: the defaults with the pack's wording over them.
  public static func slots(pack: [String: String] = [:]) -> [String: String] {
    slotDefaults.merging(pack) { _, packText in packText }
  }

  /// Does a name end in a consonant sound for Korean particles (받침)? Hangul by its final jamo; Latin by l/m/n/ng.
  public static func hasFinalConsonant(_ name: String) -> Bool {
    let t = jsTrim(name)
    if let code = jsCharCodeAt(jsSlice(t, -1), 0), code >= 0xAC00, code <= 0xD7A3 { return (Int(code) - 0xAC00) % 28 != 0 }
    return finalLatin.test(t)
  }

  private static let finalLatin = JSRegex("(?:[lmn]|ng)$", "i")

  private static func cap(_ s: String) -> String { jsToUpperCase(jsCharAt(s, 0)) + jsSlice(s, 1) }

  /// Every {{token}} value for a principal, in TS order.
  public static func tokens(_ p: Config.Principal) -> [(key: String, value: String)] {
    let f = forms(p.pronoun)
    let batchim = hasFinalConsonant(p.name)
    return [
      ("name", p.name),
      ("NAME", jsToUpperCase(p.name)),
      ("role", p.role),
      ("roleShort", p.roleShort),
      ("roleDash", p.role.isEmpty ? "," : " — \(p.role) —"),
      ("nameRole", p.roleShort.isEmpty ? p.name : "\(p.name) (\(p.roleShort))"),
      ("he", f.he),
      ("him", f.him),
      ("his", f.his),
      ("himself", f.himself),
      ("He", cap(f.he)),
      ("His", cap(f.his)),
      ("HIS", jsToUpperCase(f.his)),
      ("hes", f.hes),
      ("s", f.s),
      ("nameI", p.name + (batchim ? "이" : "가")),
      ("nameDa", p.name + (batchim ? "이다" : "다")),
      ("patternsSentence", p.patterns.isEmpty ? "" : " \(cap(f.his)) recurring patterns: \(p.patterns.joined(separator: "; ")).",
      ),
    ]
  }

  /// The tokens from the config (scope replies: config, else the pack's text, else the generic sentence; the review
  /// allowlist in words). `packTexts` = describe's `texts`.
  public static func configTokens(_ cfg: Config?, packTexts: [String: String] = [:]) -> [(key: String, value: String)] {
    configTokens(refusal: cfg?.scope.refusal, offTopicRefusal: cfg?.scope.offTopicRefusal, reviewRepos: cfg?.review.repos ?? [], packTexts: packTexts)
  }

  /// The same from the three config values it reads (nil refusals = no config).
  public static func configTokens(refusal: String?, offTopicRefusal: String?, reviewRepos repos: [String], packTexts: [String: String] = [:]) -> [(key: String, value: String)] {
    var owners: [String] = []
    for r in repos {
      let o = jsSplit(r, "/")[0]
      if !owners.contains(where: { jsStrictEquals($0, o) }) { owners.append(o) }
    }
    let one = owners.count == 1 ? owners[0] : ""
    let personal = jsTrim(refusal ?? "")
    let offTopic = jsTrim(offTopicRefusal ?? "")
    return [
      ("refusalPersonal", !personal.isEmpty ? personal : packTexts["refusalPersonal"] ?? defaultRefusalPersonal),
      ("refusalOffTopic", !offTopic.isEmpty ? offTopic : packTexts["refusalOffTopic"] ?? defaultRefusalOffTopic),
      ("reviewLinks", !one.isEmpty ? "github.com/\(one)/…" : repos.map { "github.com/" + trailingStar.replace($0, with: "/…") }.joined(separator: ", ")),
      ("reviewRepo", !one.isEmpty ? "\(one)/<repo>" : "<owner>/<repo>"),
      ("reviewScope", !one.isEmpty ? one : repos.joined(separator: ", ")),
    ]
  }

  private static let trailingStar = JSRegex(#"\/\*$"#)
  private static let slotRe = JSRegex(#"\{\{>(\w+)\}\}"#, "g")
  private static let blockRe = JSRegex(#"\{\{#(\w+)\}\}([\s\S]*?)\{\{\/\1\}\}"#, "g")
  private static let tokenRe = JSRegex(#"\{\{(\w+)\}\}"#, "g")

  /// Replaces every match with fn's value (inserted literally); the first throw wins.
  private static func expand(_ s: String, _ re: JSRegex, _ fn: (JSMatch) throws -> String) throws -> String {
    var out = ""
    var last = 0
    let u = Array(s.utf16)
    for m in re.allMatches(in: s) {
      out += jsString(utf16: u[last..<m.range.lowerBound])
      out += try fn(m)
      last = m.range.upperBound
    }
    return out + jsString(utf16: u[last...])
  }

  /// `persona(template, principal, flags, { cfg, slots })`.
  public static func render(
    _ template: String, principal p: Config.Principal, flags: PersonaFlags, configTokens: [(key: String, value: String)],
    slots: [String: String]
  ) throws(BotError) -> String {
    var t: [String: String] = [:]
    for (k, v) in tokens(p) + configTokens { t[k] = v }
    do {
      let withSlots = try expand(template, slotRe) { m in
        let k = m[1] ?? ""
        guard let v = slots[k] else { throw BotError("persona: unknown slot \(k)") }
        return v
      }
      let withBlocks = try expand(withSlots, blockRe) { m in
        let flag = m[1] ?? ""
        guard let on = flags[flag] else { throw BotError("persona: unknown block \(flag)") }
        return on ? (m[2] ?? "") : ""
      }
      return try expand(withBlocks, tokenRe) { m in
        let k = m[1] ?? ""
        guard let v = t[k] else { throw BotError("persona: unknown token \(k)") }
        return v
      }
    } catch let e as BotError {
      throw e
    } catch {
      throw BotError(jsMessage(error))
    }
  }
}

/// Everything a render needs at run time: built once at start from the config, the environment and the pack's
/// describe (the TS module-level constants ANSWER_SYSTEM_PROMPT … are `context.render(PromptTemplates.x)`).
public struct PersonaContext: Sendable {
  public var principal: Config.Principal
  public var flags: PersonaFlags
  public var slots: [String: String]
  public var configTokens: [(key: String, value: String)]

  public init(principal: Config.Principal, flags: PersonaFlags, slots: [String: String], configTokens: [(key: String, value: String)]) {
    self.principal = principal
    self.flags = flags
    self.slots = slots
    self.configTokens = configTokens
  }

  /// As TS builds it at import: `principal()`, `personaFlags()`, `promptSlots()`, `configTokens()`.
  public init(cfg: Config?, env: BotEnv, pack: PackDescription = .none) {
    principal = Persona.principal(cfg, env: env)
    flags = Persona.flags(cfg, packFlags: cfg == nil ? pack.flagsNone : pack.flags)
    slots = Persona.slots(pack: pack.slotMap)
    configTokens = Persona.configTokens(cfg, packTexts: pack.textMap)
  }

  public func render(_ template: String) throws(BotError) -> String {
    try Persona.render(template, principal: principal, flags: flags, configTokens: configTokens, slots: slots)
  }

  /// The scope gate's fixed replies (scope.ts REFUSAL_PERSONAL / REFUSAL_OFF_TOPIC).
  public var refusalPersonal: String { configTokens.first { $0.key == "refusalPersonal" }?.value ?? Persona.defaultRefusalPersonal }
  public var refusalOffTopic: String { configTokens.first { $0.key == "refusalOffTopic" }?.value ?? Persona.defaultRefusalOffTopic }
}
