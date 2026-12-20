// Defaults for the newer config blocks, and the table of risky config paths: each decided in exactly ONE place.

/// sessionMemory defaults (plan §11.G; confirmed by the owner and the lead, §10 answers 10–12): audience "answer",
/// all three record toggles on, keepSessions 200, keepDays 180, older files archived (not deleted). Change them here
/// and nowhere else.
public enum SessionMemoryDefaults {
  public static let enabled = false
  public static let recordDecisions = true
  public static let recordResults = true
  public static let recordProcess = true
  public static let audience: Config.SessionMemory.Audience = .answer
  public static let idleMin = 30
  public static let intervalMin = 30
  public static let model = "sonnet"
  public static let maxChunksPerRun = 4
  public static let keepSessions = 200
  public static let keepDays = 180
  /// Session files older than keepDays: moved to knowledge/owner-sessions/archive/ (default) or deleted.
  public static let retention: Config.SessionMemory.Retention = .archive
}

/// hub defaults (private/knowledge-hub/PLAN.md; owner decisions 2026-12-16): off until the owner picks the folder
/// (first-run tutorial or settings); every continuity source on; documents summarised with sonnet, a few per pass.
public enum HubDefaults {
  public static let enabled = false
  public static let dir = "~/SlackMe/knowledge"
  public static let intervalMin = 30
  public static let collectMemory = true
  public static let collectDualBrain = true
  public static let collectPlans = true
  public static let collectNotes = true
  public static let collectRecaps = true
  public static let docsModel = "sonnet"
  public static let maxDocsPerRun = 3
}

/// workStatus defaults (진행 현황): on — it reads only what the bot already has (the repos' pull requests through gh, the
/// Slack decisions log) and needs no model; a pass at most every 30 minutes over the last 14 days.
public enum WorkStatusDefaults {
  public static let enabled = true
  public static let intervalMin = 30
  public static let days = 14
}

/// The risky config paths, the one table (the app asks the save tool, which answers needsConfirm): a change at or
/// under any of them is saved only when the owner confirmed it. 말하기·승인 widens what is said or approved under the
/// owner's name; 신원 is who the bot speaks as; 공개 is what it publishes; 실행 is programs the bot starts and hosts it
/// reads and runs on (review.agyBin, repos, backends, mcpServers, answerSkills, rex); 비공개 자료 is what answering or
/// review runs get to read; 비용 is model spend. A pack's riskyPaths join by group label (a path a group already has is
/// not repeated).
public enum ConfigRisk {
  public static let core: [RiskyPaths] = [
    RiskyPaths(group: "말하기·승인", paths: ["trigger.channels", "trigger.questionChannels", "trigger.dms", "trigger.postMode", "trigger.markPosts", "review.enabled", "review.autoApprove", "review.ownerAutoPost"]),
    RiskyPaths(group: "신원", paths: ["principal"]),
    RiskyPaths(group: "공개", paths: ["review.site"]),
    RiskyPaths(group: "실행", paths: ["review.agyBin", "review.repos", "repos", "backends", "mcpServers", "answerSkills", "rex"]),
    RiskyPaths(group: "비공개 자료", paths: ["knowledge.chatDecisions.projects", "knowledge.ownerNotesDirs", "knowledge.ownerProfileFiles", "knowledge.channels", "knowledge.teamAuthors", "review.agyFullCheckout", "sessionMemory", "hub", "workStatus", "projects"]),
    RiskyPaths(group: "비용", paths: ["answer.model", "answer.deepEffort", "answer.quickModel", "answer.quickEffort", "answer.routerModel", "trigger.posterModel", "review.claudeModel", "review.codeReviewLevel", "review.agyModel", "knowledge.model", "knowledge.chatDecisions.model"]),
  ]

  /// A change that only narrows what goes out under the owner's name needs no confirm: practice mode on
  /// (trigger.postMode "shadow"), the bot mark on (trigger.markPosts true).
  public static func isSafe(_ path: String, after: JSONValue?) -> Bool {
    switch path {
    case "trigger.postMode": after == .string("shadow")
    case "trigger.markPosts": after == .bool(true)
    default: false
    }
  }

  /// The groups in force: core, then each pack group appended to the group with its label (or added at the end).
  public static func groups(pack: [RiskyPaths] = []) -> [RiskyPaths] {
    var out = core
    for p in pack {
      if let i = out.firstIndex(where: { $0.group == p.group }) {
        out[i].paths += p.paths.filter { path in !out[i].paths.contains(path) }
      } else {
        out.append(p)
      }
    }
    return out
  }
}
