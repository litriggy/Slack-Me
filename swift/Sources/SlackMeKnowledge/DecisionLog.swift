// knowledge.ts: turns channel conversation into a compact, link-backed decision log (knowledge/decisions.md). Only
// distilled entries are kept — never raw transcripts — so the answering model can grep it cheaply. Old months roll into
// knowledge/archive/YYYY-MM.md when the file grows past its budget. Cursors: state/knowledge-cursor.json.
import Foundation
import SlackMeKit

/// One extracted record (knowledge.ts EntrySchema).
public struct DecisionEntry: Sendable, Equatable {
  public var kind: String
  public var summary: String
  public var ts: String
  public init(kind: String, summary: String, ts: String) {
    self.kind = kind
    self.summary = summary
    self.ts = ts
  }
  public var json: JSONValue { ["kind": .string(kind), "summary": .string(summary), "ts": .string(ts)] }
}

/// The pure parts of knowledge.ts: byte-identical to TS (vectors knowledge-digest).
public enum DecisionLogText {
  public static let kinds = ["결정", "사실", "할일", "변경"]
  private static let tsRe = JSRegex(#"^\d+\.\d+$"#)
  private static let arrayRe = JSRegex(#"\[[\s\S]*\]"#)
  private static let sectionRe = JSRegex(#"^## (\d{4}-\d{2})-\d{2}\n"#, "gm")
  static let archivesRe = JSRegex(#"archives\/([A-Z0-9]+)"#)

  /// The decisions.md header (the pack may rename the title).
  public static func header(title: String) -> String {
    "# \(title)\n\n"
      + "Slack 채널에서 자동 추출한 기록이다. 각 줄의 링크가 원문이다. 원문과 다르면 원문이 맞다.\n"
      + "형식: `- [종류] 요약 — 작성자 · #채널 · 링크` (종류: 결정 / 사실 / 할일 / 변경)\n"
      + "오래된 달은 archive/YYYY-MM.md 로 옮겨진다.\n"
  }

  /// EntrySchema.safeParse: an object with kind ∈ kinds, summary of 3–400 characters, ts like "1700000000.000100". zod
  /// 4.6 measures string min/max in Unicode code points (not UTF-16 units).
  static func entry(_ x: JSONValue) -> DecisionEntry? {
    guard case let .object(o) = x, let kind = o["kind"]?.stringValue, kinds.contains(where: { jsStrictEquals($0, kind) }),
      let summary = o["summary"]?.stringValue, (3...400).contains(summary.unicodeScalars.count),
      let ts = o["ts"]?.stringValue, tsRe.test(ts)
    else { return nil }
    return DecisionEntry(kind: kind, summary: summary, ts: ts)
  }

  /// parseEntries: the first "[" … last "]" of the reply as JSON; every valid entry, the rest dropped.
  public static func parseEntries(_ raw: String) -> [DecisionEntry] {
    guard let m = arrayRe.exec(raw), let v = try? JSONParser.parse(m.value), case let .array(arr) = v else { return [] }
    return arr.compactMap(entry)
  }

  public static func formatEntry(_ e: DecisionEntry, author: String, channelName: String, link: String) -> String {
    "- [\(e.kind)] \(jsTrim(Knowledge.collapse(e.summary))) — \(author) · \(channelName) · \(link)"
  }

  /// appendEntries: lines under a "## YYYY-MM-DD" heading, skipping links already in the doc (the doc before this batch).
  public static func appendEntries(_ doc: String, day: String, lines: [String]) -> String {
    let fresh = lines.filter { l in
      let link = jsSplit(l, " · ").last ?? ""
      return !link.isEmpty && !jsIncludes(doc, link)
    }
    if fresh.isEmpty { return doc }
    let heading = "## \(day)"
    var out = jsEndsWith(doc, "\n") ? doc : "\(doc)\n"
    if !jsIncludes(out, "\n\(heading)\n") { out += "\n\(heading)\n" }
    return "\(out)\(fresh.joined(separator: "\n"))\n"
  }

  /// compact: moves the oldest "## YYYY-MM-DD" sections into the archive until the doc is under `maxBytes` (UTF-8).
  public static func compact(_ doc: String, maxBytes: Int, archive: (_ month: String, _ text: String) throws -> Void) rethrows -> String {
    var cur = doc
    while cur.utf8.count > maxBytes {
      let sections = sectionRe.allMatches(in: cur)
      if sections.count < 2 { break }
      let first = sections[0]
      let end = sections[1].index
      try archive(first[1] ?? "", jsSlice(cur, first.index, end))
      cur = jsSlice(cur, 0, first.index) + jsSlice(cur, end)
    }
    return cur
  }

  /// The decision lines of a doc ("- [" lines).
  static func entryLines(_ doc: String) -> [String] { jsSplit(doc, "\n").filter { jsStartsWith($0, "- [") } }

  /// The digest's message lines, chunked so a busy channel never produces one giant prompt (40,000 UTF-16 units).
  public static func chunks(_ items: [DigestItem]) -> [[String]] {
    var out: [[String]] = [[]]
    var size = 0
    for m in items {
      let reply = (m.replyTo.map { !$0.isEmpty && !jsStrictEquals($0, m.ts) } ?? false) ? " (reply to \(m.replyTo!))" : ""
      let l = "[\(m.ts)]\(reply) \(m.author): \(jsSlice(Knowledge.collapse(m.text), 0, 1500))"
      if size + jsLength(l) > 40_000 {
        out.append([])
        size = 0
      }
      out[out.count - 1].append(l)
      size += jsLength(l)
    }
    return out
  }

  /// The digest run's prompt (stdin) for one chunk.
  public static func prompt(channelName: String, recent: String, chunk: [String]) -> String {
    "Channel: \(channelName)\n\nExisting records (do not repeat):\n\(recent.isEmpty ? "(none)" : recent)\n\n<messages>\n\(chunk.joined(separator: "\n"))\n</messages>"
  }
}

/// What `slackme-bot digest` reads (knowledge.ts digestOnce over the legacy SlackIO): a channel's messages since a ts,
/// with author names, readable text and permalinks. SlackReader has no channel history, so this is local.
/// Implemented over B's Web API by SlackMeCore's WebAPIChannelHistory (slackio.ts: conversations.history/replies, users.info).
public protocol ChannelHistoryReader: Sendable {
  /// conversations.history since `oldest` (exclusive), oldest first.
  func channelSince(_ channel: String, oldest: String) async throws -> [ChannelHistoryMessage]
  func userName(_ user: String) async throws -> String
  /// <@U…> / <#C…> rewritten to names.
  func humanize(_ text: String) async throws -> String
  func permalink(channel: String, ts: String, threadTs: String?) -> String
  /// "#name".
  func channelName(_ channel: String) async throws -> String
}

/// One conversations.history message (the fields digestOnce reads).
public struct ChannelHistoryMessage: Sendable, Equatable {
  public var ts: String
  public var user: String
  public var text: String?
  public var threadTs: String?
  public var botId: String?
  public var subtype: String?
  public init(ts: String, user: String, text: String?, threadTs: String? = nil, botId: String? = nil, subtype: String? = nil) {
    self.ts = ts
    self.user = user
    self.text = text
    self.threadTs = threadTs
    self.botId = botId
    self.subtype = subtype
  }
}

/// knowledge.ts with state: digestMessages and the CLI's digestOnce.
@BotActor
public final class DecisionLog {
  public let ctx: KnowledgeContext
  let text: any TextEngine
  let posted: PostedLog
  /// state/knowledge-cursor.json: channel → last digested ts.
  public let cursors: JsonStore

  public init(ctx: KnowledgeContext, text: any TextEngine, posted: PostedLog) {
    self.ctx = ctx
    self.text = text
    self.posted = posted
    cursors = JsonStore("knowledge-cursor.json", dir: ctx.paths.stateDir) { .object(JSObject()) }
  }

  public var decisionsFile: String { JSPath.join(ctx.knowledgeDir, "decisions.md") }
  var archiveDir: String { JSPath.join(ctx.knowledgeDir, "archive") }
  var header: String { DecisionLogText.header(title: ctx.packText("decisionsTitle", "결정·사실 기록")) }

  func readDecisions() -> String { (try? FS.readText(decisionsFile)) ?? header }

  /// digestMessages: distils already-fetched messages of one channel into decisions.md. Returns the entries added.
  /// A model failure throws before anything is written (the loop keeps its buffer and retries).
  public func digest(channelName chName: String, items: [DigestItem]) async throws -> Int {
    let clean = items.filter { m in
      // never record our own replies (posted.ts; the channel id comes from the permalink)
      jsLength(jsTrim(m.text)) > 0
        && !posted.isOwnPost(PostedMessage(text: m.text, ts: m.ts, channel: DecisionLogText.archivesRe.exec(m.link)?[1]))
    }.jsSorted { jsCompare($0.ts, $1.ts) < 0 ? -1 : 1 }
    if clean.isEmpty { return 0 }
    var byTs: [JSKey: DigestItem] = [:]
    for m in clean { byTs[JSKey(m.ts)] = m }

    var added = 0
    var doc = readDecisions()
    let terms = ctx.privateTerms()
    let system = try ctx.persona.render(PromptTemplates.digest)
    for chunk in DecisionLogText.chunks(clean) {
      let recent = Knowledge.slice(DecisionLogText.entryLines(doc), -80).joined(separator: "\n")
      let res = try await text.run(
        TextRequest(
          prompt: DecisionLogText.prompt(channelName: chName, recent: recent, chunk: chunk), system: system, model: ctx.cfg.knowledge.model,
          timeoutSec: 300))
      let entries = DecisionLogText.parseEntries(res.text).filter {
        byTs[JSKey($0.ts)] != nil && Egress.containsPrivateTerm($0.summary, terms: terms) == nil
      }
      let out = entries.map { e in
        let m = byTs[JSKey(e.ts)]!
        return DecisionLogText.formatEntry(e, author: m.author, channelName: chName, link: m.link)
      }
      let before = doc
      doc = DecisionLogText.appendEntries(doc, day: jsUTCDay(ctx.clock.nowMs()), lines: out)
      added += DecisionLogText.entryLines(doc).count - DecisionLogText.entryLines(before).count
    }
    let archiveDir = archiveDir
    doc = try DecisionLogText.compact(doc, maxBytes: ctx.cfg.knowledge.maxDecisionsKb * 1024) { month, text in
      try FS.mkdirp(archiveDir)
      try FS.appendFile(JSPath.join(archiveDir, "\(month).md"), text)
    }
    try FS.mkdirp(ctx.knowledgeDir)
    try FS.writeFile(decisionsFile, doc)
    Log.write("knowledge", "\(chName): \(clean.count)개 메시지 → \(added)건")
    return added
  }

  /// digestOnce (`slackme-bot digest`): every knowledge channel since its cursor (first run: the last `backfillDays`).
  public func digestOnce(_ io: any ChannelHistoryReader, backfillDays: Int = 14) async throws -> Int {
    var added = 0
    for channel in ctx.cfg.knowledge.channels {
      let oldest: String
      if let stored = cursors.read()[channel], !stored.isNull {
        oldest = jsToString(stored)
      } else {
        oldest = String(Int((Double(ctx.clock.nowMs()) / 1000).rounded(.down)) - backfillDays * 86400)
      }
      let msgs = try await io.channelSince(channel, oldest: oldest).filter { m in
        !jsTruthy(m.botId.map { .string($0) }) && (m.subtype.map { $0.isEmpty || $0 == "thread_broadcast" } ?? true)
          && jsLength(jsTrim(m.text ?? "")) > 0
      }
      if msgs.isEmpty { continue }
      var items: [DigestItem] = []
      for m in msgs {
        items.append(
          DigestItem(
            ts: m.ts, author: try await io.userName(m.user), text: try await io.humanize(m.text ?? ""),
            link: io.permalink(channel: channel, ts: m.ts, threadTs: m.threadTs), replyTo: m.threadTs))
      }
      added += try await digest(channelName: try await io.channelName(channel), items: items)
      let last = msgs[msgs.count - 1].ts
      try cursors.update { v in
        var o = v.objectValue ?? JSObject()
        o[channel] = .string(last)
        v = .object(o)
      }
    }
    return added
  }
}
