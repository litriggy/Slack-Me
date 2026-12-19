// private/knowledge-hub §3.3 (K): the global Claude Code SessionStart hook (no matcher: every source) runs
//   '<abs>/slackme-guard' session-start --data-root '<abs>' || true      (timeout 5)
// and points a coding session in a work project at the knowledge folder. When hub.enabled, the folder's location passes
// HubLayout.check, the event's cwd is under a work project (knowledge.chatDecisions.projects, labelled as
// SessionProjects.workProject labels it) and <folder>/<label>/INDEX.md exists, it prints exactly one JSON object
//   {"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"<HubText.sessionStart>"}}
// which Claude Code adds to the session's context. Otherwise it prints nothing. It reads the event (stdin, capped), the
// config and whether one file exists: never the folder's contents, no writes, no network. It always exits 0 and never
// writes to stderr. Unlike session-event it fails closed: an unreadable config prints nothing. It is the only sub that
// prints to stdout, so slackme-guard's main.swift dispatches it before GuardCLI (whose outcomes carry no stdout).
import Darwin
import Foundation
import SlackMeKit

public enum SessionStart {
  /// The `slackme-guard` sub.
  public static let sub = HookCommand.Sub.sessionStart.rawValue
  /// The most stdin read (an event is a few hundred bytes); a longer one prints nothing.
  public static let maxEventBytes = 1 << 20
  static let eventName = "SessionStart"

  /// The pointer for a session starting in `cwd`, or nil. `realPath` (HubLayout.check's, when nil) and `isFile` are
  /// injected by tests: HubLayout.check refuses every temp dir (they are system folders).
  public static func context(
    cwd: String, cfg: Config, home: String, dataRoot: String, currentDirectory: String, realPath: ((String) -> String)? = nil,
    isFile: (String) -> Bool = { (try? FS.stat($0)).map { !$0.isDirectory } ?? false }
  ) -> String? {
    guard cfg.hub.enabled else { return nil }
    let projects = cfg.knowledge.chatDecisions?.projects ?? []
    let verdict =
      realPath.map { HubLayout.check(cfg.hub, home: home, dataRoot: dataRoot, projectRoots: projects, realPath: $0) }
      ?? HubLayout.check(cfg.hub, home: home, dataRoot: dataRoot, projectRoots: projects)
    // A root that is home's parent is labelled "..": that would point outside the folder.
    guard verdict.usable, let root = HubLayout.root(cfg.hub, home: home),
      let label = SessionProjects.workProject(cwd: cwd, roots: projects, home: home, currentDirectory: currentDirectory), label != "..",
      isFile(JSPath.join(HubLayout.projectDir(root: root, label: label), HubLayout.index))
    else { return nil }
    return HubText.sessionStart(root: root, label: label)
  }

  /// What the hook prints for one event: the JSON object (no newline), or "" for nothing. Never throws.
  public static func output(
    stdin: [UInt8], paths: Paths, home: String, currentDirectory: String, realPath: ((String) -> String)? = nil,
    isFile: (String) -> Bool = { (try? FS.stat($0)).map { !$0.isDirectory } ?? false }
  ) -> String {
    guard stdin.count <= maxEventBytes, case let .object(event)? = try? JSONParser.parse(utf8: stdin),
      case let .string(name)? = event["hook_event_name"], jsStrictEquals(name, eventName),
      case let .string(cwd)? = event["cwd"], !cwd.isEmpty,
      let cfg = try? ConfigLoader.load(file: paths.configFile),
      let text = context(
        cwd: cwd, cfg: cfg, home: home, dataRoot: paths.dataRoot, currentDirectory: currentDirectory, realPath: realPath, isFile: isFile)
    else { return "" }
    return JSONWriter.stringify(["hookSpecificOutput": ["hookEventName": .string(eventName), "additionalContext": .string(text)]])
  }

  /// The `slackme-guard session-start` process: SIGPIPE ignored, stdin read to EOF (at most maxEventBytes + 1), the
  /// output written in one go, exit 0 whatever happened. Paths and HOME as GuardCLI resolves them.
  public static func main() -> Never {
    signal(SIGPIPE, SIG_IGN)
    let env = ProcessInfo.processInfo.environment
    let home = env["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
    let cwd = JSPath.currentDirectory()
    let paths = GuardCLI.paths(
      GuardCLI.parse(Array(CommandLine.arguments.dropFirst())), env: env, executablePath: CommandLine.arguments.first ?? "", cwd: cwd)
    let out = output(stdin: GuardCLI.readStdin(limit: maxEventBytes + 1), paths: paths, home: home, currentDirectory: cwd)
    if !out.isEmpty { Log.writeAll(fd: 1, Array(out.utf8)) }
    exit(0)
  }
}
