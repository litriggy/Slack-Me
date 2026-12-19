// Shared helpers for agent D's knowledge tests (one namespace, so nothing collides with Render/ tests in this target).
// Every root is a temp dir: a scratch data root (TempDataRoot) and a fixture HOME — never the real home.
import Foundation
import SlackMeKnowledge
import SlackMeTesting

enum KnowledgeFixture {
  static let owner = "U0FAKEOWNER"
  static let utc = TimeZone(identifier: "UTC")!

  /// A scratch data root, a fixture HOME and a context over them (fixture principal "Alex", UTC, fake clock).
  struct World {
    let root: TempDataRoot
    let home: String
    let clock: FakeClock
    var ctx: KnowledgeContext
    let llm = FakeLLM()

    init(nowMs: Int = 1_768_446_245_678, env: [String: String] = [:], configure: (inout Config) -> Void = { _ in }) throws {
      root = try TempDataRoot()
      home = try TempDataRoot.makeTempDir("slackme-home-")
      clock = FakeClock(nowMs)
      var cfg = try root.config()
      configure(&cfg)
      ctx = KnowledgeContext(cfg: cfg, paths: root.paths, env: root.env(env), clock: clock, home: home, timeZone: utc)
    }

    var paths: Paths { root.paths }
    var knowledge: String { root.paths.knowledgeDir }
    var state: String { root.paths.stateDir }

    @BotActor func service(projectsDir: String? = nil, runner: (any HistoryRunner)? = nil) -> BotKnowledge {
      BotKnowledge(ctx: ctx, text: llm, runner: runner ?? HistoryStubRunner(), projectsDir: projectsDir)
    }

    /// The text requests the fake model got, in order.
    var textRequests: [TextRequest] {
      llm.calls.compactMap { if case let .text(r) = $0 { r } else { nil } }
    }

    func remove() {
      root.remove()
      FS.rm(home, recursive: true)
    }
  }

  /// Sets a file's mtime (ms since the epoch).
  static func setMtime(_ path: String, _ ms: Double) {
    var times = [timeval](repeating: timeval(), count: 2)
    let sec = Int((ms / 1000).rounded(.down))
    let usec = Int32((ms - Double(sec) * 1000) * 1000)
    times[0] = timeval(tv_sec: sec, tv_usec: usec)
    times[1] = timeval(tv_sec: sec, tv_usec: usec)
    _ = utimes(path, &times)
  }

  /// One JSONL line.
  static func line(_ v: JSONValue) -> String { JSONWriter.stringify(v) }

  /// Writes lines as a JSONL file (each + "\n"), creating its directory.
  static func writeJSONL(_ path: String, _ lines: [String]) throws {
    try FS.mkdirp(JSPath.dirname(path))
    try FS.writeFile(path, lines.map { $0 + "\n" }.joined())
  }

  /// Every file under `dir` (recursive), with its text.
  static func tree(_ dir: String) -> [(path: String, text: String)] {
    guard let names = try? FS.readdir(dir) else { return [] }
    var out: [(String, String)] = []
    for n in names.sorted() {
      let p = JSPath.join(dir, n)
      if (try? FS.stat(p))?.isDirectory == true {
        out += tree(p)
      } else {
        out.append((p, String(decoding: (try? FS.readFile(p)) ?? [], as: UTF8.self)))
      }
    }
    return out
  }
}

/// A git/gh runner that replays canned stdout per command and records the calls.
final class HistoryStubRunner: HistoryRunner, @unchecked Sendable {
  private let lock = NSLock()
  private var replies: [(match: (String, [String]) -> Bool, reply: Result<String, BotError>)] = []
  private(set) var calls: [(exe: String, args: [String])] = []

  func on(_ match: @escaping (String, [String]) -> Bool, _ reply: Result<String, BotError>) {
    lock.lock()
    defer { lock.unlock() }
    replies.append((match, reply))
  }

  func run(_ exe: String, _ args: [String], timeoutMs: Int?) async throws -> String {
    let r: Result<String, BotError>? = {
      lock.lock()
      defer { lock.unlock() }
      calls.append((exe, args))
      return replies.last { $0.match(exe, args) }?.reply
    }()
    guard let r else { throw BotError("spawn \(exe) ENOENT") }
    return try r.get()
  }
}
