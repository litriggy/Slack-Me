// repos.ts: a dedicated, read-only clone per configured repo at origin/<branch>, owned by the bot (a hard reset to
// origin is safe there). Concurrent callers share one in-flight sync (two questions never fetch the same repo at once).
import Foundation
import SlackMeKit

/// syncRepos as the core and the loop call it (RepoSyncer; tests may fake it).
public protocol RepoSyncing: Sendable {
  /// `syncRepos(specs, maxAgeSec, force)`: every repo's head, in spec order. Concurrent calls share the in-flight
  /// sync (whatever its arguments, as TS).
  func sync(_ specs: [Config.Repo], maxAgeSec: Int, force: Bool) async throws -> [RepoHead]
}

@BotActor
public final class RepoSyncer: RepoSyncing {
  private let paths: Paths
  private let childEnv: [String: String]
  private let clock: any Clock
  private let log: CoreLog
  /// state/repo-fetch.json: repo name → when it was last fetched (ms).
  private let fetchedAt: JsonStore
  private var inflight: Task<[RepoHead], any Error>?

  /// `childEnv`: the environment of every git/gh child — the connector env (ChildEnvs.connector with the pack's
  /// stripEnv), never the bot's own wholesale (TS execFile inherited process.env).
  public init(paths: Paths, childEnv: [String: String], clock: any Clock = SystemClock(), log: CoreLog = .standard) {
    self.paths = paths
    self.childEnv = childEnv
    self.clock = clock
    self.log = log
    fetchedAt = JsonStore("repo-fetch.json", dir: paths.stateDir) { .object([:]) }
  }

  public func sync(_ specs: [Config.Repo], maxAgeSec: Int, force: Bool = false) async throws -> [RepoHead] {
    if inflight == nil {
      // Promise.all: every repo starts now; the first failure (in time) rejects, the others still run to the end.
      let tasks = specs.map { s in Task { @BotActor in try await self.syncOne(s, maxAgeSec: maxAgeSec, force: force) } }
      inflight = Task { @BotActor in
        defer { self.inflight = nil }
        return try await promiseAll(tasks)
      }
    }
    return try await inflight!.value
  }

  private func syncOne(_ spec: Config.Repo, maxAgeSec: Int, force: Bool) async throws -> RepoHead {
    let dir = JSPath.join(paths.reposDir, spec.name)
    try FS.mkdirp(paths.reposDir)
    let lastValue = fetchedAt.read()[spec.name]
    let last = lastValue.map { jsToNumber($0) } ?? 0
    let stale = force || Double(clock.nowMs()) - last > Double(maxAgeSec) * 1000

    if !FS.exists(JSPath.join(dir, ".git")) {
      log.write("repos", "clone \(spec.slug)")
      _ = try await run("gh", ["repo", "clone", spec.slug, dir, "--", "--branch", spec.branch, "--single-branch"], cwd: nil, timeoutSec: 600)
      try markFetched(spec.name)
    } else if stale {
      do {
        try await git(dir, "fetch", "--quiet", "--prune", "origin", spec.branch)
        try await git(dir, "checkout", "--quiet", "-B", spec.branch, "origin/\(spec.branch)")
        try await git(dir, "reset", "--quiet", "--hard", "origin/\(spec.branch)")
        try await git(dir, "clean", "-fdq")
        try markFetched(spec.name)
      } catch {
        // Answer from the last good checkout rather than failing the question.
        log.write("repos", "fetch failed for \(spec.slug), using cached checkout:", jsMessage(error))
      }
    }
    let parts = jsSplit(try await git(dir, "log", "-1", "--format=%h%x09%cs"), "\t")
    return RepoHead(name: spec.name, slug: spec.slug, branch: spec.branch, sha: parts[0], date: parts.count > 1 ? parts[1] : "undefined")
  }

  private func markFetched(_ name: String) throws {
    let now = Double(clock.nowMs())
    try fetchedAt.update { m in
      var o = m.objectValue ?? JSObject()
      o[name] = .number(now)
      m = .object(o)
    }
  }

  @discardableResult
  private func git(_ cwd: String, _ args: String...) async throws -> String {
    jsTrim(try await run("git", args, cwd: cwd, timeoutSec: 180))
  }

  /// execFile: stdout on success; otherwise Node's "Command failed: <file> <args…>\n<stderr>".
  private func run(_ file: String, _ args: [String], cwd: String?, timeoutSec: Int) async throws -> String {
    let r = try await ProcessRunner.run(
      ProcessSpec(file, args, environment: childEnv, cwd: cwd, timeout: .seconds(timeoutSec), stdoutLimit: 16 << 20, registry: .shared))
    if r.stdoutTruncated { throw BotError("stdout maxBuffer length exceeded", name: "RangeError") }
    if r.exitCode != 0 || r.timedOut { throw BotError("Command failed: \(([file] + args).joined(separator: " "))\n\(r.stderrText)") }
    return r.stdoutText
  }
}

/// Promise.all over already-started tasks: the values in order, or the first error in time (the rest keep running).
func promiseAll<T: Sendable>(_ tasks: [Task<T, any Error>]) async throws -> [T] {
  if tasks.isEmpty { return [] }
  let box = AllBox<T>(count: tasks.count)
  return try await withCheckedThrowingContinuation { cont in
    box.start(cont)
    for (i, t) in tasks.enumerated() {
      Task {
        do { box.ok(i, try await t.value) } catch { box.fail(error) }
      }
    }
  }
}

private final class AllBox<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var results: [T?]
  private var remaining: Int
  private var cont: CheckedContinuation<[T], any Error>?

  init(count: Int) {
    results = Array(repeating: nil, count: count)
    remaining = count
  }

  func start(_ c: CheckedContinuation<[T], any Error>) {
    lock.lock()
    cont = c
    lock.unlock()
  }

  func ok(_ i: Int, _ v: T) {
    lock.lock()
    results[i] = v
    remaining -= 1
    let c = remaining == 0 ? cont : nil
    if c != nil { cont = nil }
    let values = results.compactMap { $0 }
    lock.unlock()
    c?.resume(returning: values)
  }

  func fail(_ e: any Error) {
    lock.lock()
    let c = cont
    cont = nil
    lock.unlock()
    c?.resume(throwing: e)
  }
}
