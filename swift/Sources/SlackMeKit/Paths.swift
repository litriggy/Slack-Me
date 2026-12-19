import Foundation

/// Where things live (config.ts ROOT, DATA_ROOT, WORKSPACE, …). A value, never a global: pass it in.
///
///   codeRoot  the code: templates/, vendor/. Read-only inside the app bundle.
///             SLACKME_CODE_ROOT; else derived from the executable (…/swift/.build/<cfg>/x → the checkout,
///             X.app/Contents/MacOS/x → X.app/Contents/Resources/bot); else the working directory.
///   dataRoot  this install's data: config/, .env, workspace/, state/, review/, profile/, .claude-home/.
///             SLACKME_DATA_ROOT (made absolute), else the code root (a checkout run in place).
///   stateDir  <dataRoot>/state; in a debug (test) build SLACKME_TEST_STATE_DIR can move it (testStateVariable).
public struct Paths: Sendable, Equatable {
  public var codeRoot: String
  public var dataRoot: String
  public var stateDir: String
  /// config/slackme.json.
  public var configFile: String

  /// config.ts CONFIG_NAMES, in preference order.
  public static let configNames = ["slackme.json"]

  public init(codeRoot: String, dataRoot: String, stateDir: String? = nil) {
    self.codeRoot = codeRoot
    self.dataRoot = dataRoot
    self.stateDir = stateDir ?? JSPath.join(dataRoot, "state")
    let candidates = Paths.configNames.map { JSPath.join(dataRoot, "config", $0) }
    configFile = candidates.first { FileManager.default.fileExists(atPath: $0) } ?? candidates[0]
  }

  /// From the environment, as config.ts does.
  public static func resolve(
    env: [String: String] = ProcessInfo.processInfo.environment,
    executablePath: String = CommandLine.arguments.first ?? "",
    cwd: String = JSPath.currentDirectory()
  ) -> Paths {
    let code: String
    if let c = env["SLACKME_CODE_ROOT"], !c.isEmpty {
      code = JSPath.resolve([c], cwd: cwd)
    } else {
      code = derivedCodeRoot(executablePath: JSPath.resolve([executablePath], cwd: cwd)) ?? cwd
    }
    let data = (env["SLACKME_DATA_ROOT"].flatMap { $0.isEmpty ? nil : $0 }).map { JSPath.resolve([$0], cwd: cwd) } ?? code
    return Paths(codeRoot: code, dataRoot: data, stateDir: testStateDir(env))
  }

  /// The variable a debug (test) build reads to keep its state outside the data root, so a test's binaries never touch
  /// an install's state. A release build has none: it never reads it and does not even carry the name.
  public static let testStateVariable: String? = {
    #if SLACKME_TEST_STATE
    "SLACKME_TEST_STATE_DIR"
    #else
    nil
    #endif
  }()

  /// The state folder testStateVariable names, if set and not empty.
  public static func testStateDir(_ env: [String: String]) -> String? {
    testStateVariable.flatMap { env[$0] }.flatMap { $0.isEmpty ? nil : $0 }
  }

  /// The code root an executable implies, if any.
  public static func derivedCodeRoot(executablePath exe: String) -> String? {
    if let r = exe.range(of: "/swift/.build/") { return String(exe[..<r.lowerBound]) }
    if let r = exe.range(of: ".app/Contents/MacOS/") { return String(exe[..<r.lowerBound]) + ".app/Contents/Resources/bot" }
    return nil
  }

  /// The ONLY directory the answering model runs in: repos/, knowledge/, AGENTS.md.
  public var workspace: String { JSPath.join(dataRoot, "workspace") }
  public var reposDir: String { JSPath.join(workspace, "repos") }
  public var knowledgeDir: String { JSPath.join(workspace, "knowledge") }
  /// Empty HOME for sandboxed model runs.
  public var sandboxHome: String { JSPath.join(dataRoot, ".claude-home") }
  /// PR review work area: jobs/, repos/, site/.
  public var reviewDir: String { JSPath.join(dataRoot, "review") }
  public var profileDir: String { JSPath.join(dataRoot, "profile") }
  public var configDir: String { JSPath.join(dataRoot, "config") }
  public var envFile: String { JSPath.join(dataRoot, ".env") }
  public var templatesDir: String { JSPath.join(codeRoot, "templates") }
  /// A file in the state dir.
  public func state(_ name: String) -> String { JSPath.join(stateDir, name) }
  /// state/claude-sessions.queue: the session pointers the global Claude Code hook appends (SessionPointer lines).
  public var claudeSessionsQueue: String { state("claude-sessions.queue") }
  /// review/repos/<owner>__<name>: the bare clone a PR review works from (review.ts prepare, review-tour.ts cloneDir;
  /// a repo without "/" gives "<repo>__undefined", as TS).
  public func reviewClone(repo: String) -> String {
    let parts = jsSplit(repo, "/")
    return JSPath.join(reviewDir, "repos", "\(parts[0])__\(parts.count > 1 ? parts[1] : "undefined")")
  }
}

/// Which work project a coding session belongs to (chat-decisions.ts workProject): shared by B's session-event filter
/// and D's reader.
public enum SessionProjects {
  private static let slash = JSRegex("/", "g")

  /// The project label for `cwd` (its root relative to `home`, "/" → "-"; the root's basename when that is empty), or
  /// nil when cwd is under none of `roots` ("~/x" roots expand with `home`; a relative cwd resolves against
  /// `currentDirectory`).
  public static func workProject(cwd: String, roots: [String], home: String, currentDirectory: String = JSPath.currentDirectory()) -> String? {
    let c = JSPath.resolve([cwd], cwd: currentDirectory)
    for r in roots {
      let root = JSPath.resolve([expandHome(r, home: home)], cwd: currentDirectory)
      if c == root || jsStartsWith(c, root + "/") {
        let label = slash.replace(JSPath.relative(home, root, cwd: currentDirectory), with: "-")
        return label.isEmpty ? JSPath.basename(root) : label
      }
    }
    return nil
  }
}

/// `expandHome(p)` (config.ts): "~/x" → <home>/x, anything else unchanged.
public func expandHome(_ p: String, home: String = NSHomeDirectory()) -> String {
  jsStartsWith(p, "~/") ? JSPath.join(home, jsSlice(p, 2)) : p
}
