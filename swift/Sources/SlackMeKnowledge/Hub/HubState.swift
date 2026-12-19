// state/hub.json: what the app shows about the knowledge folder and the bot-owned answer copy, and the manifests of
// what the pass wrote (owner-only, like everything under state/; answer runs cannot read it). Shape (Swift only):
//   {"v":1,"lastRunAt":ms,"enabled":bool,"audience":"answer|owner","docsMark":"<sha>","dir":"/abs/folder",
//    "location":{"verdict":"ok|warn|refuse","message":"…"},
//    "projects":{"<label>":{"decisions":n,"sessions":n,"docs":n,"memory":n,"dualBrain":n,"plans":n,"notes":n,
//                           "manual":n,"lastActivity":"YYYY-MM-DD"}},
//    "team":{"slackDecisions":n,"docs":n,"manual":n},
//    "answer":{"dir":"/abs/workspace/knowledge/hub","files":n,"teamDocs":n,
//              "projects":{"<label>":{"docs":n,"memory":n,"dualBrain":n,"plans":n,"notes":n}}},
//    "skipped":{"<category>":n},"warnings":["…"],"previousDirs":["/abs/old-folder"],
//    "manifests":{"/abs/folder":{"<relative path>":{"sha":"<sha256 hex>","source":"<kind>"}}},
//    "answerManifest":{"<relative path>":{"sha":"…","source":"<kind>"}}}
// Every count, category and warning is about the last pass; nothing here carries file content. Numbers read back are
// never trusted: a non-finite or out-of-range one reads as 0 (review L4).
import Foundation
import SlackMeKit

public struct HubState: Sendable, Equatable {
  /// One file the pass wrote: its content's sha256 and what made it (decisions, sessions, memory, dual-brain, plans,
  /// notes, docs, slack-decisions, index). `prev`: while a pass is rewriting it in the owner's folder, the sha it had
  /// before (a pass killed between claiming and writing leaves either content, both still the pass's).
  public struct Entry: Sendable, Equatable {
    public var sha: String
    public var source: String
    public var prev: String?
    public init(sha: String, source: String, prev: String? = nil) {
      self.sha = sha
      self.source = source
      self.prev = prev
    }
    init(json v: JSONValue) {
      let r = RecordReader(v)
      self.init(sha: r.string("sha"), source: r.string("source"), prev: r.optString("prev"))
    }
    var json: JSONValue {
      var o: JSObject = ["sha": .string(sha), "source": .string(source)]
      if let prev { o["prev"] = .string(prev) }
      return .object(o)
    }
  }

  /// What one folder of the owner's tree holds after the last pass.
  public struct Counts: Sendable, Equatable {
    public var decisions = 0
    public var sessions = 0
    public var docs = 0
    public var memory = 0
    public var dualBrain = 0
    public var plans = 0
    public var notes = 0
    /// Files the owner put there (by name; never read).
    public var manual = 0
    public var slackDecisions = 0
    /// The newest day among its decisions, session records and documents.
    public var lastActivity: String?
    public init() {}

    init(json v: JSONValue) {
      let r = RecordReader(v)
      decisions = r.int("decisions")
      sessions = r.int("sessions")
      docs = r.int("docs")
      memory = r.int("memory")
      dualBrain = r.int("dualBrain")
      plans = r.int("plans")
      notes = r.int("notes")
      manual = r.int("manual")
      slackDecisions = r.int("slackDecisions")
      lastActivity = r.optString("lastActivity")
    }

    var projectJSON: JSONValue {
      var o: JSObject = [
        "decisions": .number(Double(decisions)), "sessions": .number(Double(sessions)), "docs": .number(Double(docs)),
        "memory": .number(Double(memory)), "dualBrain": .number(Double(dualBrain)), "plans": .number(Double(plans)),
        "notes": .number(Double(notes)), "manual": .number(Double(manual)),
      ]
      if let lastActivity { o["lastActivity"] = .string(lastActivity) }
      return .object(o)
    }

    var teamJSON: JSONValue {
      ["slackDecisions": .number(Double(slackDecisions)), "docs": .number(Double(docs)), "manual": .number(Double(manual))]
    }
  }

  /// What one project folder of the answer copy holds.
  public struct AnswerCounts: Sendable, Equatable {
    public var docs = 0
    public var memory = 0
    public var dualBrain = 0
    public var plans = 0
    public var notes = 0
    public init() {}
    init(json v: JSONValue) {
      let r = RecordReader(v)
      docs = r.int("docs")
      memory = r.int("memory")
      dualBrain = r.int("dualBrain")
      plans = r.int("plans")
      notes = r.int("notes")
    }
    var json: JSONValue {
      [
        "docs": .number(Double(docs)), "memory": .number(Double(memory)), "dualBrain": .number(Double(dualBrain)), "plans": .number(Double(plans)),
        "notes": .number(Double(notes)),
      ]
    }
  }

  public var lastRunAt: Double = 0
  /// hub.enabled at the last pass or stand-down; turning the folder back on runs a pass at once.
  public var enabled: Bool?
  /// sessionMemory.audience at the last pass; a change runs a pass at once (review L3).
  public var audience: String?
  /// state/docs as the last pass saw it (ids and meta.json size/mtime); a change runs a pass at once.
  public var docsMark: String?
  /// The owner's folder the last usable pass wrote to (expanded).
  public var dir: String?
  /// HubLayout.check's verdict at the last pass: "ok", "warn" or "refuse", and its message.
  public var verdict: String?
  public var message: String?
  public var projects: [(key: String, value: Counts)] = []
  public var team = Counts()
  /// The answer copy: its folder, what each project holds there, the team's summaries.
  public var answerDir: String?
  public var answerProjects: [(key: String, value: AnswerCounts)] = []
  public var answerTeamDocs = 0
  public var skipped: [(key: String, value: Int)] = []
  public var warnings: [String] = []
  /// Folders an earlier hub.dir pointed to: left as they were (the app says so).
  public var previousDirs: [String] = []
  /// Owner's folder → what the pass wrote there (relative path → entry). Kept per folder, so pointing hub.dir back to
  /// an earlier folder finds its files still owned.
  public var manifests: [(key: String, value: [(key: String, value: Entry)])] = []
  /// What the pass wrote in the answer copy (relative to it).
  public var answerManifest: [(key: String, value: Entry)] = []
  var extra = JSObject()

  public init() {}

  public static func == (a: HubState, b: HubState) -> Bool { JSONWriter.stringify(a.json) == JSONWriter.stringify(b.json) }

  /// A count read back: 0 unless it is a finite whole number in range (review L4).
  static func count(_ v: JSONValue?) -> Int {
    guard let d = v?.numberValue, d.isFinite, d >= 0, d < 9e15 else { return 0 }
    return Int(d)
  }

  /// The manifest of one owner's folder.
  public func manifest(_ dir: String) -> [String: Entry] {
    var out: [String: Entry] = [:]
    for (k, v) in manifests.first(where: { $0.key == dir })?.value ?? [] { out[k] = v }
    return out
  }

  static func sorted(_ files: [String: Entry]) -> [(key: String, value: Entry)] {
    files.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }.map { (key: $0.key, value: $0.value) }
  }

  /// Replaces one owner's folder manifest (paths sorted, so the file is stable).
  public mutating func setManifest(_ dir: String, _ files: [String: Entry]) {
    let list = Self.sorted(files)
    if let i = manifests.firstIndex(where: { $0.key == dir }) {
      if list.isEmpty { manifests.remove(at: i) } else { manifests[i].value = list }
    } else if !list.isEmpty {
      manifests.append((dir, list))
    }
  }

  /// The answer copy's manifest as a lookup.
  public var answerFiles: [String: Entry] {
    var out: [String: Entry] = [:]
    for (k, v) in answerManifest { out[k] = v }
    return out
  }

  public mutating func setAnswerFiles(_ files: [String: Entry]) { answerManifest = Self.sorted(files) }

  static let known: Set<String> = [
    "v", "lastRunAt", "enabled", "audience", "docsMark", "dir", "location", "projects", "team", "answer", "skipped", "warnings", "previousDirs",
    "manifests", "answerManifest",
  ]

  public init(json v: JSONValue) {
    let r = RecordReader(v)
    if let t = r.optNumber("lastRunAt"), t.isFinite, t >= 0 { lastRunAt = t }
    enabled = r.optBool("enabled")
    audience = r.optString("audience")
    docsMark = r.optString("docsMark")
    dir = r.optString("dir")
    if case let .object(l)? = r.o["location"] {
      let lr = RecordReader(.object(l))
      verdict = lr.optString("verdict")
      message = lr.optString("message")
    }
    for (k, c) in r.o["projects"]?.objectValue ?? JSObject() { projects.append((k, Counts(json: c))) }
    if let t = r.o["team"], case .object = t { team = Counts(json: t) }
    if case let .object(a)? = r.o["answer"] {
      let ar = RecordReader(.object(a))
      answerDir = ar.optString("dir")
      answerTeamDocs = Self.count(ar.o["teamDocs"])
      for (k, c) in ar.o["projects"]?.objectValue ?? JSObject() { answerProjects.append((k, AnswerCounts(json: c))) }
    }
    for (k, n) in r.o["skipped"]?.objectValue ?? JSObject() { skipped.append((k, Self.count(n))) }
    warnings = r.strings("warnings")
    previousDirs = r.strings("previousDirs")
    for (d, files) in r.o["manifests"]?.objectValue ?? JSObject() {
      manifests.append((d, (files.objectValue ?? JSObject()).map { (key: $0.key, value: Entry(json: $0.value)) }))
    }
    answerManifest = (r.o["answerManifest"]?.objectValue ?? JSObject()).map { (key: $0.key, value: Entry(json: $0.value)) }
    extra = r.extra(Self.known)
  }

  public var json: JSONValue {
    var o = JSObject()
    o["v"] = 1
    o["lastRunAt"] = .number(lastRunAt)
    if let enabled { o["enabled"] = .bool(enabled) }
    if let audience { o["audience"] = .string(audience) }
    if let docsMark { o["docsMark"] = .string(docsMark) }
    if let dir { o["dir"] = .string(dir) }
    if let verdict {
      var l: JSObject = ["verdict": .string(verdict)]
      if let message { l["message"] = .string(message) }
      o["location"] = .object(l)
    }
    var p = JSObject()
    for (k, c) in projects { p[k] = c.projectJSON }
    o["projects"] = .object(p)
    o["team"] = team.teamJSON
    var ap = JSObject()
    for (k, c) in answerProjects { ap[k] = c.json }
    var a: JSObject = ["files": .number(Double(answerManifest.count)), "teamDocs": .number(Double(answerTeamDocs)), "projects": .object(ap)]
    if let answerDir { a["dir"] = .string(answerDir) }
    o["answer"] = .object(a)
    var s = JSObject()
    for (k, n) in skipped { s[k] = .number(Double(n)) }
    o["skipped"] = .object(s)
    o["warnings"] = .array(warnings.map { .string($0) })
    if !previousDirs.isEmpty { o["previousDirs"] = .array(previousDirs.map { .string($0) }) }
    var m = JSObject()
    for (d, files) in manifests {
      var f = JSObject()
      for (k, e) in files { f[k] = e.json }
      m[d] = .object(f)
    }
    o["manifests"] = .object(m)
    var am = JSObject()
    for (k, e) in answerManifest { am[k] = e.json }
    o["answerManifest"] = .object(am)
    for (k, v) in extra where o[k] == nil { o[k] = v }
    return .object(o)
  }
}
