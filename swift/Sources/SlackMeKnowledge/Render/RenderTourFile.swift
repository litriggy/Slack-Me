import Foundation
import SlackMeKit

extension Render.Tour {
  /// cli.ts `tours`: the latest review of every PR that has a result (reviews.json is oldest first).
  public static func latestPerPR(_ jobs: [ReviewJob]) -> [ReviewJob] {
    var seen = Set<JSKey>()
    var out: [ReviewJob] = []
    for j in jobs.reversed() where j.result != nil {
      let key = JSKey("\(j.repo)#\(j.number)")
      if seen.contains(key) { continue }
      seen.insert(key)
      out.append(j)
    }
    return out
  }

  /// review-tour.ts tourFile's name: `<repo name>-<number>-<head sha7>.html`.
  public static func fileName(repo: String, number: Int, head: String) -> String {
    JSPath.basename("\(jsSplit(repo, "/").last ?? "")-\(number)-\(jsSlice(head, 0, 7)).html")
  }

  /// A child the way execFileSync runs it: the output, or a throw on a non-zero exit ("Command failed: <cmd args>"
  /// + "\n<stderr>"), a time limit ("spawnSync <cmd> ETIMEDOUT") or more output than maxBuffer ("… ENOBUFS").
  static func execFile(
    _ cmd: String, _ args: [String], cwd: String?, env: [String: String], timeout: Duration, maxBuffer: Int = 64 << 20,
    registry: ChildRegistry?
  ) async throws -> String {
    let r: ProcessResult
    do {
      r = try await ProcessRunner.run(
        ProcessSpec(cmd, args, environment: env, cwd: cwd, timeout: timeout, stdoutLimit: maxBuffer, stderrLimit: maxBuffer, registry: registry))
    } catch let e as ProcessError {
      throw BotError("spawnSync \(cmd) \(e.code)")
    }
    if r.timedOut { throw BotError("spawnSync \(cmd) ETIMEDOUT") }
    if r.stdoutTruncated { throw BotError("spawnSync \(cmd) ENOBUFS") }
    guard r.exitCode == 0 else {
      let err = r.stderrText
      throw BotError("Command failed: \(([cmd] + args).joined(separator: " "))\(err.isEmpty ? "" : "\n\(err)")")
    }
    return r.stdoutText
  }

  /// review-tour.ts writeTour(job, r, {dir, base, clone}): builds the tour from the clone (`git`, fetching a missing
  /// base/head once by sha), renders it with vendor/pr-tour's highlight.js, and writes
  /// <dir>/<repo>-<n>-<sha7>.html (dir 0700, file 0600, tmp + rename). `base` defaults to result.pr.baseSha, else
  /// `gh api repos/<repo>/pulls/<n> --jq .base.sha`. git and gh get `childEnv` (the connector env, PLAN §4(b)).
  public static func write(
    repo: String, number: Int, result r: ReviewResult, paths: Paths, dir: String?, base: String?, clone: String?, collation: Locale,
    childEnv: [String: String], registry: ChildRegistry? = .shared
  ) async throws -> String {
    let clone = clone ?? paths.reviewClone(repo: repo)
    let git: Git = { args in
      try await execFile("git", args, cwd: clone, env: childEnv, timeout: .seconds(60), registry: registry)
    }
    var baseSha = base ?? r.pr.baseSha ?? ""
    if baseSha.isEmpty {
      // prBase: older results ask GitHub (read-only).
      baseSha = jsTrim(try await execFile("gh", ["api", "repos/\(repo)/pulls/\(number)", "--jq", ".base.sha"], cwd: nil, env: childEnv, timeout: .seconds(60), registry: registry))
    }
    // The clone may not hold an old base (or a force-pushed head): fetch those two commits once, by sha.
    var missing: [String] = []
    for sha in [baseSha, r.pr.headSha] {
      let ok = try? await ProcessRunner.run(
        ProcessSpec("git", ["cat-file", "-e", "\(sha)^{commit}"], environment: childEnv, cwd: clone, timeout: .seconds(10), registry: registry))
      if ok?.exitCode != 0 || ok?.timedOut == true { missing.append(sha) }
    }
    if !missing.isEmpty { _ = try await git(["fetch", "--quiet", "--no-tags", "origin"] + missing) }
    let tour = try await build(repo: repo, number: number, result: r, base: baseSha, collation: collation, git: git)
    let vendor = JSPath.join(paths.codeRoot, "vendor", "pr-tour")
    let html = try render(tour, hljs: try FS.readText(JSPath.join(vendor, "highlight.min.js")), license: try FS.readText(JSPath.join(vendor, "highlight.LICENSE")))
    let dir = dir ?? paths.state("review-tours")
    try FS.mkdirp(dir, mode: 0o700)
    chmod(dir, 0o700)
    let file = JSPath.join(dir, fileName(repo: repo, number: number, head: r.pr.headSha))
    let tmp = "\(file).\(getpid()).tmp"
    try FS.writeFile(tmp, html, mode: 0o600)
    try FS.rename(tmp, file)
    return file
  }
}
