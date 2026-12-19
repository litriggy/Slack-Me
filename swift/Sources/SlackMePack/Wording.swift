// <data-root>/config/wording.json (private/mcp-skills/DESIGN.md §2.2): an install's prompt wording as data. `slots`
// fill {{>slot}} passages (over PromptTemplates.slotDefaults), `texts` are the fixed texts packText() looks up, `flags`
// name the {{#flag}} sections the slots use, each turned on by an mcpServers id. Optional: without it every prompt
// keeps the defaults. A file that is there but wrong is never half-used: LocalPack reports it as its configError (the
// bot then runs in shadow and says why).
import Foundation
import SlackMeKit

public struct Wording: Sendable, Equatable {
  public var slots: [(key: String, text: String)]
  public var texts: [(key: String, text: String)]
  /// Flag name → the mcpServers id whose server turns it on.
  public var flags: [(flag: String, server: String)]

  public init(slots: [(key: String, text: String)] = [], texts: [(key: String, text: String)] = [], flags: [(flag: String, server: String)] = []) {
    self.slots = slots
    self.texts = texts
    self.flags = flags
  }

  public static func == (a: Wording, b: Wording) -> Bool {
    a.slots.elementsEqual(b.slots, by: ==) && a.texts.elementsEqual(b.texts, by: ==) && a.flags.elementsEqual(b.flags, by: ==)
  }

  /// What reading the file came to.
  public enum Loaded: Sendable, Equatable {
    /// No file: nothing to apply.
    case absent
    case ok(Wording)
    /// There, but unreadable or wrong: why (never applied in part).
    case invalid(String)

    public var wording: Wording? { if case let .ok(w) = self { w } else { nil } }
    public var problem: String? { if case let .invalid(p) = self { p } else { nil } }
  }

  /// `<data-root>/config/wording.json`.
  public static func file(_ paths: Paths) -> String { JSPath.join(paths.dataRoot, "config", "wording.json") }

  /// Reads and checks the file. Never throws.
  public static func load(_ paths: Paths) -> Loaded {
    let f = file(paths)
    guard FS.exists(f) else { return .absent }
    let text: String
    do { text = try FS.readText(f) } catch { return .invalid("config/wording.json을 읽지 못했어요: \(jsMessage(error))") }
    switch parse(text) {
    case let .success(w): return .ok(w)
    case let .failure(e): return .invalid("config/wording.json: \(e.message)")
    }
  }

  /// The core's own flags: a wording flag may not take their names.
  public static let coreFlags: Set<String> = ["review", "actions"]

  private static let word = JSRegex(#"^\w+$"#)
  private static let blockRe = JSRegex(#"\{\{#(\w+)\}\}"#, "g")
  private static let endRe = JSRegex(#"\{\{\/(\w+)\}\}"#, "g")
  private static let tokenRe = JSRegex(#"\{\{(\w+)\}\}"#, "g")
  private static let slotRe = JSRegex(#"\{\{>(\w+)\}\}"#, "g")
  /// A section marker the renderer left behind.
  private static let leftoverRe = JSRegex(#"\{\{[#/>]\w+\}\}"#)

  /// The {{token}} names a slot may use: the principal's and the config's (Persona).
  static var knownTokens: Set<String> {
    Set(Persona.tokens(Config.Principal()).map { $0.key } + Persona.configTokens(refusal: nil, offTopicRefusal: nil, reviewRepos: []).map { $0.key })
  }

  /// The file's text → the wording, or what is wrong with it (the first problem, "path: why").
  public static func parse(_ text: String) -> Result<Wording, BotError> {
    let raw: JSONValue
    do { raw = try JSONParser.parse(text) } catch { return .failure(BotError("JSON 형식 오류 (\(jsSlice(jsMessage(error), 0, 120)))")) }
    guard case let .object(o) = raw else { return .failure(BotError("최상위가 객체가 아니에요")) }
    if let k = o.keys.first(where: { !["slots", "texts", "flags"].contains($0) }) {
      return .failure(BotError("\(k): 모르는 키예요 (slots, texts, flags만)"))
    }
    func pairs(_ key: String) -> Result<[(String, String)], BotError> {
      guard let v = o[key] else { return .success([]) }
      guard case let .object(m) = v else { return .failure(BotError("\(key): 객체여야 해요")) }
      var out: [(String, String)] = []
      for (k, x) in m {
        guard case let .string(s) = x else { return .failure(BotError("\(key).\(k): 문자열이어야 해요")) }
        out.append((k, s))
      }
      return .success(out)
    }
    let slots: [(String, String)]
    let texts: [(String, String)]
    let flags: [(String, String)]
    switch (pairs("slots"), pairs("texts"), pairs("flags")) {
    case let (.success(s), .success(t), .success(f)):
      slots = s
      texts = t
      flags = f
    case let (.failure(e), _, _), let (_, .failure(e), _), let (_, _, .failure(e)):
      return .failure(e)
    }
    let known = Set(PromptTemplates.slotDefaults.map { $0.key })
    let flagNames = Set(flags.map { $0.0 })
    for (f, server) in flags {
      if !word.test(f) { return .failure(BotError("flags.\(f): 플래그 이름은 영문자·숫자·_만 돼요")) }
      if coreFlags.contains(f) { return .failure(BotError("flags.\(f): 코어 플래그라 여기서 정할 수 없어요")) }
      if !ConfigLoader.mcpServerId.test(server) { return .failure(BotError("flags.\(f): mcpServers id 모양이 아니에요 (\(server))")) }
    }
    let tokens = knownTokens
    for (k, s) in slots {
      if !known.contains(k) { return .failure(BotError("slots.\(k): 없는 슬롯이에요")) }
      if let m = slotRe.allMatches(in: s).first { return .failure(BotError("slots.\(k): 슬롯 안에 슬롯(\(m[0] ?? ""))은 못 써요")) }
      for m in blockRe.allMatches(in: s) {
        let f = m[1] ?? ""
        if !flagNames.contains(f) && !coreFlags.contains(f) { return .failure(BotError("slots.\(k): 정의되지 않은 플래그 {{#\(f)}}예요")) }
      }
      for m in endRe.allMatches(in: s) {
        let f = m[1] ?? ""
        if !flagNames.contains(f) && !coreFlags.contains(f) { return .failure(BotError("slots.\(k): 정의되지 않은 플래그 {{/\(f)}}예요")) }
      }
      for m in tokenRe.allMatches(in: s) {
        let t = m[1] ?? ""
        if !tokens.contains(t) { return .failure(BotError("slots.\(k): 모르는 토큰 {{\(t)}}이에요")) }
      }
    }
    // Each slot rendered as the bot will (every flag on, then every flag off): an unclosed, stray or nested section —
    // which the renderer would leave in the prompt as text — is refused here instead.
    let flagsAll = flagNames.union(coreFlags)
    let configTokens = Persona.configTokens(refusal: nil, offTopicRefusal: nil, reviewRepos: [])
    for (k, s) in slots {
      for on in [true, false] {
        let out: String
        do {
          out = try Persona.render(
            s, principal: Config.Principal(), flags: Dictionary(uniqueKeysWithValues: flagsAll.map { ($0, on) }), configTokens: configTokens, slots: [:])
        } catch {
          return .failure(BotError("slots.\(k): \(error.message)"))
        }
        if let m = leftoverRe.exec(out) { return .failure(BotError("slots.\(k): 닫히지 않았거나 겹친 섹션이 있어요 (\(m[0] ?? ""))")) }
      }
    }
    return .success(Wording(slots: slots.map { (key: $0.0, text: $0.1) }, texts: texts.map { (key: $0.0, text: $0.1) }, flags: flags.map { (flag: $0.0, server: $0.1) }))
  }
}
