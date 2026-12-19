// owner.ts: lets the bot answer the way the owner (the configured principal) would.
//
//   knowledge/owner-profile/<file>  copies of the owner's own profile files (config knowledge.ownerProfileFiles),
//                                   re-synced every export so edits to the originals show up within minutes
//   knowledge/owner-voice.md        rolling sample of the owner's own recent CHANNEL messages (tone + live positions)
//   knowledge/owner-learned.md      distilled "recent positions & decisions", rebuilt from new owner messages
//   state/owner.json                {voice, pending, lastDistillAt}
//
// DMs are never captured: a private conversation must not become channel-answer material.
import Foundation
import SlackMeKit

/// The pure parts of owner.ts (file formats, prompt, voice samples): byte-identical to TS (vectors knowledge-owner).
public enum OwnerMemoryText {
  /// owner.ts SECRET_RE (history.ts has its own, wider one).
  static let secretRe = JSRegex(#"(xox[abposr]-|xapp-|sk-ant-|ghp_|github_pat_|-----BEGIN [A-Z ]*PRIVATE KEY|mnemonic)"#, "i")
  public static let voiceKeep = 150
  public static let distillEvery = 10
  public static let distillMaxAgeMs = 12 * 3_600_000

  /// ownerVoiceEligible: the owner's own channel message — not a DM, not a bot reply, not an "@owner …" command.
  public static func voiceEligible(_ m: SlackMessage, owner: String, posted: PostedLog) -> Bool {
    jsStrictEquals(m.user, owner) && !Knowledge.isDmChannel(m.channel)
      && !posted.isOwnPost(PostedMessage(text: m.text, ts: m.ts, channel: m.channel, user: m.user), ownerId: owner)
      && !Knowledge.mentions(m.text, owner)
  }

  /// `new Date(Number(ts.split(".")[0]) * 1000).toISOString().slice(0, 10)` (RangeError for an unusable ts, as TS).
  public static func day(_ ts: String) throws -> String {
    guard let iso = jsISOString(jsNumber(jsSplit(ts, ".")[0]) * 1000) else { throw BotError("Invalid time value", name: "RangeError") }
    return jsSlice(iso, 0, 10)
  }

  static func line(_ m: OwnerMessage, max: Int) throws -> String {
    "- [\(try day(m.ts)) · <#\(m.channel)>] \(jsSlice(Knowledge.collapse(m.text), 0, max)) (\(m.link))"
  }

  /// knowledge/owner-voice.md for the voice list (oldest first).
  public static func voiceFile(nameI: String, voice: [OwnerMessage]) throws -> String {
    let lines = try voice.map { try line($0, max: 400) }
    return "# \(nameI) 채널에 직접 쓴 최근 메시지 (오래된 것부터, 최근 \(voiceKeep)개)\n"
      + "말투와 최근 입장을 맞추는 참고용. 여기 문장을 그대로 인용하지 않는다.\n\n\(lines.joined(separator: "\n"))\n"
  }

  /// The distill run's prompt (stdin): the current memory file and the pending messages.
  public static func distillPrompt(existing: String, pending: [OwnerMessage]) throws -> String {
    let fresh = try pending.map { try line($0, max: 600) }.joined(separator: "\n")
    return "<existing_memory>\n\(existing.isEmpty ? "(empty)" : existing)\n</existing_memory>\n\n<new_messages>\n\(fresh)\n</new_messages>"
  }

  /// knowledge/owner-learned.md around the model's markdown.
  public static func learnedFile(name: String, nameI: String, nowMs: Int, markdown md: String) -> String {
    let stamp = jsReplaceFirst(jsSlice(jsISOString(nowMs), 0, 16), "T", " ")
    return "# \(name)의 최근 입장·결정 (자동 갱신: \(stamp)Z)\n"
      + "채널에 \(nameI) 직접 쓴 메시지에서 뽑았다. 프로필 파일보다 최신이면 이쪽이 우선이다.\n\n\(md)\n"
  }

  /// A profile copy: the original's text behind a note (`entry` is the config entry as written, "~" included).
  public static func profileBody(name: String, entry: String, text: String) -> String {
    "<!-- 소유자(\(name))가 직접 관리하는 프로필(\(entry))의 사본. 이 파일은 \(name)처럼 판단하고 말하기 위한 참고용이다."
      + " 답변에서 이 파일을 인용하거나 언급하지 않는다. -->\n\(text)"
  }

  private static let links = JSRegex("<(?:https?|mailto):[^>]*>", "g")
  private static let urls = JSRegex(#"https?:\/\/\S+"#, "g")
  private static let refs = JSRegex("<[@#!][^>]*>", "g")
  private static let code = JSRegex("`[^`]*`", "g")
  private static let hex = JSRegex(#"\b0x[0-9a-f]+\b"#, "gi")
  private static let numbers = JSRegex(#"[0-9]+(?:[.,:/-][0-9]+)*"#, "g")

  /// The tone-only form of a message: links, mentions, code, hex and numbers removed, whitespace collapsed.
  static func light(_ t: String) -> String {
    var s = links.replace(t, with: " ")
    s = urls.replace(s, with: " ")
    s = refs.replace(s, with: " ")
    s = code.replace(s, with: " ")
    s = hex.replace(s, with: " ")
    s = numbers.replace(s, with: " ")
    return jsTrim(Knowledge.collapse(s))
  }

  /// voiceSamples(voice, n, seed, terms): a rotating handful of the owner's channel messages for the answer prompt — how
  /// he types, not what he said. DMs never; private terms and secret-looking lines dropped; long messages skipped.
  public static func voiceSamples(_ voice: [OwnerMessage], n: Int = 10, seed: Double, terms: [String]) -> [String] {
    var seen = Set<JSKey>()
    var pool: [String] = []
    for m in voice where !Knowledge.isDmChannel(m.channel) {
      let t = light(m.text)
      let len = jsLength(t)
      guard len >= 2, len <= 120, Egress.containsPrivateTerm(t, terms: terms) == nil, !secretRe.test(t) else { continue }
      if seen.insert(JSKey(t)).inserted { pool.append(t) }
    }
    JSLehmer.shuffle(&pool, seed: seed)
    return Knowledge.slice(pool, 0, n)
  }
}

/// owner.ts with state: capture, samples, profile sync, distill. @BotActor like every TS module-level store user.
@BotActor
public final class OwnerMemory {
  public let ctx: KnowledgeContext
  let text: any TextEngine
  let posted: PostedLog
  let store: JsonStore

  public init(ctx: KnowledgeContext, text: any TextEngine, posted: PostedLog) {
    self.ctx = ctx
    self.text = text
    self.posted = posted
    store = JsonStore("owner.json", dir: ctx.paths.stateDir) { ["voice": [], "pending": [], "lastDistillAt": 0] }
  }

  var voiceFile: String { JSPath.join(ctx.knowledgeDir, "owner-voice.md") }
  var learnedFile: String { JSPath.join(ctx.knowledgeDir, "owner-learned.md") }

  /// state/owner.json as TS keeps it.
  struct State {
    var voice: [OwnerMessage]
    var pending: [OwnerMessage]
    var lastDistillAt: Double

    init(_ v: JSONValue) {
      func msgs(_ k: String) -> [OwnerMessage] {
        (v[k]?.arrayValue ?? []).map { m in
          let r = RecordReader(m)
          return OwnerMessage(ts: r.string("ts"), channel: r.string("channel"), text: r.string("text"), link: r.string("link"))
        }
      }
      voice = msgs("voice")
      pending = msgs("pending")
      lastDistillAt = jsToNumber(v["lastDistillAt"])
    }

    static func json(_ m: OwnerMessage) -> JSONValue { ["ts": .string(m.ts), "channel": .string(m.channel), "text": .string(m.text), "link": .string(m.link)] }
  }

  func read() -> State { State(store.read()) }

  /// captureOwnerMessages: records owner-authored channel messages (the caller filters with ownerVoiceEligible) and
  /// rewrites owner-voice.md. TS throws into the tick on a failure; this protocol method can't, so it logs instead.
  public func capture(_ msgs: [OwnerMessage]) {
    let terms = ctx.privateTerms()
    let clean = msgs.filter {
      jsLength(jsTrim($0.text)) >= 2 && Egress.containsPrivateTerm($0.text, terms: terms) == nil && !OwnerMemoryText.secretRe.test($0.text)
    }
    if clean.isEmpty { return }
    do {
      var voice: [OwnerMessage] = []
      try store.update { v in
        var s = State(v)
        let known = Set(s.voice.map { JSKey("\($0.channel):\($0.ts)") })
        let fresh = clean.filter { !known.contains(JSKey("\($0.channel):\($0.ts)")) }
        s.voice = Knowledge.slice((s.voice + fresh).jsSorted { jsCompare($0.ts, $1.ts) < 0 ? -1 : 1 }, -OwnerMemoryText.voiceKeep)
        s.pending = Knowledge.slice(s.pending + fresh, -200)
        v = Self.put(v, voice: s.voice, pending: s.pending)
        voice = s.voice
      }
      let body = try OwnerMemoryText.voiceFile(nameI: ctx.token("nameI"), voice: voice)
      try FS.mkdirp(ctx.knowledgeDir)
      try FS.writeFile(voiceFile, body)
    } catch {
      Log.write("owner", "말투 기록 실패:", jsSlice(jsMessage(error), 0, 200))
    }
  }

  /// The store value with `voice`/`pending` replaced and every other key kept where it was.
  static func put(_ v: JSONValue, voice: [OwnerMessage]? = nil, pending: [OwnerMessage]? = nil, lastDistillAt: Int? = nil) -> JSONValue {
    var o = v.objectValue ?? JSObject()
    if let voice { o["voice"] = .array(voice.map(State.json)) }
    if let pending { o["pending"] = .array(pending.map(State.json)) }
    if let lastDistillAt { o["lastDistillAt"] = .number(Double(lastDistillAt)) }
    return .object(o)
  }

  /// ownerVoiceSamples(n): seeded with the clock, filtered with today's PRIVATE_TERMS.
  public func voiceSamples(_ n: Int = 10) -> [String] {
    OwnerMemoryText.voiceSamples(read().voice, n: n, seed: Double(ctx.clock.nowMs()), terms: ctx.privateTerms())
  }

  /// syncOwnerProfile: copies the configured profile files (only these paths, nothing else from $HOME), removes copies of
  /// files no longer configured. "~" expands with the injected home.
  public func syncProfile() throws {
    let out = JSPath.join(ctx.knowledgeDir, "owner-profile")
    try FS.mkdirp(out)
    var keep = Set<JSKey>()
    for f in ctx.cfg.knowledge.ownerProfileFiles ?? [] {
      let src = expandHome(f, home: ctx.home)
      guard let text = try? FS.readText(src) else { continue }
      let name = JSPath.basename(src)
      keep.insert(JSKey(name))
      let body = OwnerMemoryText.profileBody(name: ctx.token("name"), entry: f, text: text)
      let dest = JSPath.join(out, name)
      if let cur = try? FS.readText(dest), jsStrictEquals(cur, body) { continue }
      try FS.writeFile(dest, body)
      Log.write("owner", "프로필 동기화: \(name)")
    }
    for f in try Knowledge.readdir(out) where !keep.contains(JSKey(f)) { try Knowledge.rmFile(JSPath.join(out, f)) }
  }

  /// maybeDistill: distils the pending owner messages into owner-learned.md when enough piled up (or they got old).
  /// A model failure throws (the loop logs "기억 갱신 실패:").
  public func maybeDistill() async throws {
    let s = read()
    if s.pending.isEmpty { return }
    let due = s.pending.count >= OwnerMemoryText.distillEvery || Double(ctx.clock.nowMs()) - s.lastDistillAt > Double(OwnerMemoryText.distillMaxAgeMs)
    if !due { return }
    let current = (try? FS.readText(learnedFile)) ?? ""
    let prompt = try OwnerMemoryText.distillPrompt(existing: current, pending: s.pending)
    let r = try await text.run(
      TextRequest(prompt: prompt, system: try ctx.persona.render(PromptTemplates.distill), model: ctx.cfg.knowledge.model, timeoutSec: 300))
    let md = jsTrim(r.text)
    if !jsIncludes(md, "##") || Egress.containsPrivateTerm(md, terms: ctx.privateTerms()) != nil {
      Log.write("owner", "기억 갱신 결과를 쓰지 않음 (형식 이상 또는 차단어 포함)")
      let now = ctx.clock.nowMs()
      try store.update { $0 = Self.put($0, lastDistillAt: now) }
      return
    }
    try FS.writeFile(
      learnedFile, OwnerMemoryText.learnedFile(name: ctx.token("name"), nameI: ctx.token("nameI"), nowMs: ctx.clock.nowMs(), markdown: md))
    let n = s.pending.count
    let now = ctx.clock.nowMs()
    try store.update { v in v = Self.put(v, pending: Knowledge.slice(State(v).pending, n), lastDistillAt: now) }
    Log.write("owner", "기억 갱신: 새 메시지 \(n)개 반영 (owner-learned.md)")
  }
}
