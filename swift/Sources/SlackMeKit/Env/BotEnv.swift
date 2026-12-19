import Foundation

/// `process.env` as the TS bot sees it after config.ts ran: the real environment plus every .env key it lacks
/// (dotenv never overrides), and SLACKME_DATA_ROOT made absolute when it was set. A value: build it once at start
/// (`BotEnv.load`) and pass it on; child environments are built FROM it (never inherit ours wholesale).
public struct BotEnv: Sendable, Equatable {
  public private(set) var vars: [String: String]

  public init(_ vars: [String: String]) { self.vars = vars }

  /// The process environment + <dataRoot>/.env (a missing or unreadable .env is fine, as with dotenv).
  public static func load(paths: Paths, base: [String: String] = ProcessInfo.processInfo.environment) -> BotEnv {
    var v = base
    if let data = FileManager.default.contents(atPath: paths.envFile) {
      Dotenv.populate(&v, fileText: String(decoding: data, as: UTF8.self))
    }
    if let d = v["SLACKME_DATA_ROOT"], !d.isEmpty { v["SLACKME_DATA_ROOT"] = paths.dataRoot }
    return BotEnv(v)
  }

  public subscript(_ key: String) -> String? {
    get { vars[key] }
    set { vars[key] = newValue }
  }

  /// `env(name, false)`: trimmed, "" when unset.
  public func optional(_ name: String) -> String { jsTrim(vars[name] ?? "") }

  /// `env(name)` (config.ts): trimmed; throws the TS message when empty.
  public func require(_ name: String) throws -> String {
    let v = optional(name)
    if v.isEmpty { throw BotError("환경변수 \(name)이(가) 비어 있습니다 (.env 확인)") }
    return v
  }
}
