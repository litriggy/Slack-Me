// Config as JSON, for tests only (the vectors compare it with what the TypeScript bot's loadConfig() returned).
import SlackMeKit

extension Config {
  /// `loadConfig` of an empty object `{}`: every default.
  public static var defaults: Config { try! ConfigLoader.parse(text: "{}") }

  /// The parsed config as JSON, for the config vectors (Vectors/config.jsonl: what the TypeScript bot's loadConfig()
  /// returned, kept by hand since): every field the loader decodes, then the file's other top-level keys as given
  /// (`raw`: the file's object). The bot itself never turns its config back into JSON.
  public func json(raw: JSONValue) -> JSONValue {
    func strs(_ a: [String]) -> JSONValue { .array(a.map { .string($0) }) }
    func int(_ i: Int) -> JSONValue { .number(Double(i)) }
    var o = JSObject()
    o["principal"] = [
      "name": .string(principal.name), "role": .string(principal.role), "roleShort": .string(principal.roleShort),
      "pronoun": .string(principal.pronoun.rawValue), "patterns": strs(principal.patterns),
    ]
    o["slack"] = ["workspaceUrl": .string(slack.workspaceUrl)]
    o["watcher"] = ["enabled": .bool(watcher.enabled)]
    o["persona"] = ["learnVoice": .bool(persona.learnVoice)]
    o["scope"] = ["refusal": .string(scope.refusal), "offTopicRefusal": .string(scope.offTopicRefusal)]
    o["repos"] = .array(repos.map { ["name": .string($0.name), "slug": .string($0.slug), "branch": .string($0.branch)] })
    o["repoMaxAgeSec"] = int(repoMaxAgeSec)
    o["repoRefreshIntervalSec"] = int(repoRefreshIntervalSec)
    o["answer"] = [
      "model": .string(answer.model), "deepEffort": .string(answer.deepEffort.rawValue), "quickModel": .string(answer.quickModel),
      "quickEffort": .string(answer.quickEffort.rawValue), "routerModel": .string(answer.routerModel),
      "timeoutSec": int(answer.timeoutSec), "maxConcurrent": int(answer.maxConcurrent), "threadMessages": int(answer.threadMessages),
    ]
    o["trigger"] = [
      "channels": strs(trigger.channels), "questionChannels": strs(trigger.questionChannels), "dms": .bool(trigger.dms),
      "posterModel": .string(trigger.posterModel),
      "postMode": .string(trigger.postMode.rawValue), "markPosts": .bool(trigger.markPosts),
      "maxRepliesPerThread": int(trigger.maxRepliesPerThread),
    ]
    if let p = poll {
      o["poll"] = [
        "daySec": int(p.daySec), "nightSec": int(p.nightSec), "dayMaxSec": int(p.dayMaxSec),
        "dayStartHour": int(p.dayStartHour), "dayEndHour": int(p.dayEndHour),
      ]
    }
    var k = JSObject()
    k["channels"] = strs(knowledge.channels)
    k["intervalSec"] = int(knowledge.intervalSec)
    k["model"] = .string(knowledge.model)
    k["maxDecisionsKb"] = int(knowledge.maxDecisionsKb)
    if let t = knowledge.teamAuthors { k["teamAuthors"] = strs(t) }
    if let t = knowledge.ownerNotesDirs { k["ownerNotesDirs"] = strs(t) }
    if let t = knowledge.ownerProfileFiles { k["ownerProfileFiles"] = strs(t) }
    if let c = knowledge.chatDecisions {
      k["chatDecisions"] = ["projects": strs(c.projects), "intervalMin": int(c.intervalMin), "model": .string(c.model)]
    }
    o["knowledge"] = .object(k)
    var r = JSObject()
    r["enabled"] = .bool(review.enabled)
    r["repos"] = strs(review.repos)
    r["agyBin"] = .string(review.agyBin)
    r["agyModel"] = .string(review.agyModel)
    r["agyFullCheckout"] = .bool(review.agyFullCheckout)
    r["claudeModel"] = .string(review.claudeModel)
    r["codeReviewLevel"] = .string(review.codeReviewLevel.rawValue)
    r["timeoutMin"] = int(review.timeoutMin)
    r["maxDiffKb"] = int(review.maxDiffKb)
    r["ownerAutoPost"] = .bool(review.ownerAutoPost)
    r["autoApprove"] = .bool(review.autoApprove)
    r["approvalTtlHours"] = .number(review.approvalTtlHours)
    r["maxQueue"] = int(review.maxQueue)
    r["maxRunsPerPrPerDay"] = int(review.maxRunsPerPrPerDay)
    if let d = review.doc {
      var doc = JSObject()
      doc["id"] = .string(d.id)
      doc["bodyId"] = .string(d.bodyId)
      if let a = d.anchorId { doc["anchorId"] = .string(a) }
      doc["url"] = .string(d.url)
      r["doc"] = .object(doc)
    }
    if let s = review.site { r["site"] = ["slug": .string(s.slug), "url": .string(s.url)] }
    o["review"] = .object(r)
    let known: Set<String> = [
      "principal", "slack", "watcher", "persona", "scope", "repos", "repoMaxAgeSec", "repoRefreshIntervalSec", "answer",
      "trigger", "poll", "knowledge", "review",
    ]
    // `__proto__` is no key of a JS object built from it (the loadConfig output never had it).
    for (key, v) in raw.objectValue ?? JSObject() where !known.contains(key) && key != "__proto__" && o[key] == nil { o[key] = v }
    return .object(o)
  }
}
