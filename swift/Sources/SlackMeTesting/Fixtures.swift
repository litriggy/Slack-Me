import Foundation
import os
@_exported import SlackMeKit

/// Where the checkout is (for swift/Tests/Fixtures and swift/Tests/Vectors). SLACKME_TEST_REPO_ROOT wins; else found by
/// walking up from this source file (also when #filePath is prefix-mapped to "./…": then from the working directory) and
/// from the working directory, looking for swift/Package.swift next to swift/Tests/Fixtures/data-root.
public enum TestRepo {
  public static let root: String = {
    if let r = ProcessInfo.processInfo.environment["SLACKME_TEST_REPO_ROOT"], !r.isEmpty { return r }
    let cwd = JSPath.currentDirectory()
    let here = JSPath.resolve([#filePath], cwd: cwd)
    for start in [JSPath.dirname(here), cwd] {
      var dir = start
      while true {
        if FS.exists(JSPath.join(dir, "swift", "Package.swift")) && FS.exists(JSPath.join(dir, "swift", "Tests", "Fixtures", "data-root")) { return dir }
        let up = JSPath.dirname(dir)
        if up == dir { break }
        dir = up
      }
    }
    fatalError("SlackMeTesting: cannot find the checkout (set SLACKME_TEST_REPO_ROOT)")
  }()

  public static var fixtureDataRoot: String { JSPath.join(root, "swift", "Tests", "Fixtures", "data-root") }
}

/// A scratch copy of swift/Tests/Fixtures/data-root (principal "Alex", fake ids, no .env) with its own state dir:
/// SLACKME_DATA_ROOT = the copy, SLACKME_TEST_STATE_DIR = a separate temp dir.
public struct TempDataRoot: Sendable {
  public let base: String
  public let paths: Paths

  public init(copyFixture: Bool = true) throws {
    base = try TempDataRoot.makeTempDir("slackme-test-")
    let data = JSPath.join(base, "data")
    if copyFixture {
      try FileManager.default.copyItem(atPath: TestRepo.fixtureDataRoot, toPath: data)
    } else {
      try FS.mkdirp(data)
    }
    let state = JSPath.join(base, "state")
    try FS.mkdirp(state, mode: 0o700)
    paths = Paths(codeRoot: TestRepo.root, dataRoot: data, stateDir: state)
  }

  /// The fixture config, as loadConfig() reads it.
  public func config() throws -> Config { try ConfigLoader.load(file: paths.configFile) }

  /// A test bot's environment (no .env): SLACKME_DATA_ROOT and SLACKME_TEST_STATE_DIR plus `extra`.
  public func env(_ extra: [String: String] = [:]) -> BotEnv {
    var v = ["SLACKME_DATA_ROOT": paths.dataRoot, "SLACKME_TEST_STATE_DIR": paths.stateDir, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    for (k, x) in extra { v[k] = x }
    return BotEnv(v)
  }

  public func remove() { FS.rm(base, recursive: true) }

  /// mkdtemp under $TMPDIR.
  public static func makeTempDir(_ prefix: String) throws -> String {
    var template = Array(JSPath.join(NSTemporaryDirectory(), "\(prefix)XXXXXX").utf8CString)
    guard let p = mkdtemp(&template) else { throw BotError("mkdtemp failed") }
    return JSPath.resolve([String(cString: p)], cwd: "/")
  }
}

/// A clock tests move by hand.
public final class FakeClock: Clock, Sendable {
  private let t: OSAllocatedUnfairLock<Int>
  public init(_ ms: Int = 0) { t = OSAllocatedUnfairLock(initialState: ms) }
  public func nowMs() -> Int { t.withLock { $0 } }
  public func set(_ ms: Int) { t.withLock { $0 = ms } }
  public func advance(_ ms: Int) { t.withLock { $0 += ms } }
}
