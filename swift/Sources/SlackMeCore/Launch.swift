// slackme-bot's command line (wave 2): the command, its arguments and the data root named on it.
//
// Paths.resolve falls back to the code root when nothing names a data root (config.ts did the same). For a binary built
// inside a checkout that is the checkout's own live data, and `run` would then take over the bot running there. So the
// commands that act on a data root (run, ask, probe) start only when one is named explicitly: `--data-root <dir>` on the
// command line, or a non-empty SLACKME_DATA_ROOT in the process environment. The app always passes one.
import Foundation
import SlackMeKit

public enum LaunchArgs {
  public static let dataRootFlag = "--data-root"
  /// The commands that refuse to start without an explicitly named data root (mcp: the built-in Rex server reads the
  /// data root's config and approvals).
  public static let needExplicitDataRoot: Set<String> = ["run", "ask", "probe", "canary", "mcp"]

  public struct Parsed: Sendable, Equatable {
    /// The command name ("run" when none is given).
    public var command: String
    /// Its arguments, without the data-root option.
    public var args: [String]
    /// The option's value as given (nil: not on the command line).
    public var dataRoot: String?
    public init(command: String, args: [String], dataRoot: String?) {
      self.command = command
      self.args = args
      self.dataRoot = dataRoot
    }
  }

  public struct UsageError: Error, Equatable, CustomStringConvertible {
    public let message: String
    public var description: String { message }
  }

  /// argv WITHOUT argv[0]: `--data-root <dir>` or `--data-root=<dir>` anywhere, at most once; the first other word is the
  /// command, the rest its arguments.
  public static func parse(_ argv: [String]) throws -> Parsed {
    var rest: [String] = []
    var root: String?
    var i = 0
    while i < argv.count {
      let a = argv[i]
      var value: String?
      if a == dataRootFlag {
        guard i + 1 < argv.count else { throw UsageError(message: "\(dataRootFlag) 뒤에 데이터 폴더가 없어요") }
        value = argv[i + 1]
        i += 2
      } else if a.hasPrefix(dataRootFlag + "=") {
        value = String(a.dropFirst(dataRootFlag.count + 1))
        i += 1
      } else {
        rest.append(a)
        i += 1
        continue
      }
      guard let v = value, !v.isEmpty else { throw UsageError(message: "\(dataRootFlag)의 데이터 폴더가 비어 있어요") }
      guard root == nil else { throw UsageError(message: "\(dataRootFlag)는 한 번만 줄 수 있어요") }
      root = v
    }
    return Parsed(command: rest.first ?? "run", args: Array(rest.dropFirst()), dataRoot: root)
  }

  /// A data root is named explicitly: the option, or a non-empty SLACKME_DATA_ROOT in the PROCESS environment (not
  /// BotEnv, which sets the key itself and merges .env).
  public static func explicitDataRoot(_ p: Parsed, processEnv: [String: String]) -> Bool {
    p.dataRoot != nil || !(processEnv["SLACKME_DATA_ROOT"] ?? "").isEmpty
  }

  /// nil: go ahead. Else the refusal for a command that needs an explicitly named data root and has none: run, ask and
  /// probe always; every command when the code root is inside an app bundle (…/X.app/Contents/…), whose folder is no
  /// place for config or state (help never gets here).
  public static func refusal(_ p: Parsed, processEnv: [String: String], codeRoot: String) -> String? {
    guard !explicitDataRoot(p, processEnv: processEnv) else { return nil }
    let ask = "slackme-bot \(p.command): 데이터 폴더를 정해 주세요 — \(dataRootFlag) <폴더> 또는 SLACKME_DATA_ROOT=<폴더>. "
    if needExplicitDataRoot.contains(p.command) {
      return ask + "정하지 않으면 코드 폴더(\(codeRoot))를 데이터로 쓰게 되고, 거기서 도는 봇을 멈출 수 있어서 시작하지 않아요."
    }
    if inAppBundle(codeRoot) { return ask + "앱 안의 코드 폴더(\(codeRoot))에는 설정이나 기록을 쓰지 않아요." }
    return nil
  }

  /// A path inside an app bundle's Contents.
  static func inAppBundle(_ path: String) -> Bool { path.contains(".app/Contents/") || path.hasSuffix(".app/Contents") }

  /// The option's value as an absolute path (relative to `cwd`), for SLACKME_DATA_ROOT.
  public static func absolute(_ dataRoot: String, cwd: String = JSPath.currentDirectory()) -> String {
    JSPath.resolve([dataRoot], cwd: cwd)
  }
}
