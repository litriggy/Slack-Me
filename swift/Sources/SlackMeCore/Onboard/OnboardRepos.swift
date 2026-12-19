// `onboard discover`, the repo part (no model): git work trees under the likely code roots (~, ~/code, ~/dev, ~/src,
// ~/projects, ~/Developer, ~/work, ~/git; at most 3 levels below each), with a GitHub remote normalised the way the app
// and SaveInit take it (https://github.com/<owner>/<repo>), ranked by the owner's own commits in the last 90 days
// (`git log --all -F --author=<user.email of that repo, else global> --since=…`), then by the newest commit.
//
// Only directory names and git metadata are read (git config, git log): never a file's contents, never a raw remote
// (it can carry a token). Hidden folders, Library/ and node_modules/ are never entered (.build/ is hidden), nor —
// directly under home — the folders macOS guards with a privacy prompt (Desktop, Documents, Downloads, Pictures, Movies,
// Music, Public) and Applications; a root that is a link into one of them is skipped too. Unreadable folders are
// skipped silently. Symlinked folders are not followed.
import Darwin
import Foundation
import SlackMeKit

enum OnboardRepos {
  static let subRoots = ["code", "dev", "src", "projects", "Developer", "work", "git"]
  static let maxDepth = 3
  /// The commit window (days).
  static let days = 90
  static let maxListed = 12
  static let maxSuggested = 5
  /// At most this many work trees are looked at (a bound on the git calls).
  static let maxTrees = 300
  /// Never entered, anywhere (besides hidden folders).
  static let skipped: Set<String> = ["Library", "node_modules"]
  /// Never entered directly under home.
  static let privateHome: Set<String> = ["Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music", "Public", "Applications", "Library"]

  static let noGit = "git을 찾지 못해 레포를 확인하지 못했어요 · Xcode Command Line Tools를 설치해 주세요"

  struct Repo: Sendable, Equatable {
    var url: String
    var localPath: String
    /// The owner's commits in the window.
    var commits: Int
    /// The newest commit's time (unix seconds; 0: none).
    var lastCommit: Int
    var suggested = false

    var reason: String { commits > 0 ? "최근 \(OnboardRepos.days)일 내 커밋 \(commits)개" : "최근 \(OnboardRepos.days)일 내 커밋 없음" }

    var json: JSONValue {
      .object(JSObject([("url", .string(url)), ("localPath", .string(localPath)), ("reason", .string(reason)), ("suggested", .bool(suggested))]))
    }
  }

  struct Found: Sendable {
    var repos: [Repo] = []
    var problems: [String] = []
  }

  static func roots(home: String) -> [String] { [home] + subRoots.map { JSPath.join(home, $0) } }

  static func discover(_ ctx: OnboardContext) async -> Found {
    ctx.progress("onboard: 이 맥의 git 레포를 찾는 중…")
    let trees = workTrees(roots: ctx.repoRoots ?? roots(home: ctx.home), home: ctx.home)
    if trees.isEmpty { return Found() }
    guard let git = ctx.find("git") else { return Found(problems: [noGit]) }
    var env = ChildEnvs.connector(env: ctx.env, stripEnv: ctx.stripEnv)
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GIT_OPTIONAL_LOCKS"] = "0"
    let since = ctx.clock.nowMs() / 1000 - days * 86_400
    return Found(repos: rank(await inspect(trees, git: git, env: env, since: since)))
  }

  // MARK: the walk

  /// Work trees (a folder with a `.git` entry: a folder, or a file for worktrees and submodules) in walk order, one per
  /// real path; a work tree is not descended into. Home itself never counts (a dotfiles repo there).
  static func workTrees(roots: [String], home: String) -> [String] {
    let realHome = realPath(home) ?? home
    var out: [String] = []
    var seen: Set<String> = []
    func walk(_ dir: String, depth: Int, isHome: Bool) {
      guard out.count < maxTrees, let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return }
      if !isHome && names.contains(".git") {
        if seen.insert(realPath(dir) ?? dir).inserted { out.append(dir) }
        return
      }
      guard depth < maxDepth else { return }
      for n in names.sorted() where !n.hasPrefix(".") && !skipped.contains(n) && !(isHome && privateHome.contains(n)) {
        let p = JSPath.join(dir, n)
        if isDirectory(p) { walk(p, depth: depth + 1, isHome: false) }
      }
    }
    for root in roots {
      guard let real = realPath(root) else { continue }
      let isHome = real == realHome
      if !isHome && insidePrivate(real, home: realHome) { continue }
      walk(root, depth: 0, isHome: isHome)
    }
    return out
  }

  /// A folder itself (lstat: a link to one is not).
  static func isDirectory(_ p: String) -> Bool {
    var st = Darwin.stat()
    return lstat(p, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
  }

  static func realPath(_ p: String) -> String? {
    guard let r = Darwin.realpath(p, nil) else { return nil }
    defer { free(r) }
    return String(cString: r)
  }

  /// Under one of home's private folders (or Library).
  static func insidePrivate(_ real: String, home: String) -> Bool {
    privateHome.contains { name in
      let dir = JSPath.join(home, name)
      return real == dir || real.hasPrefix(dir + "/")
    }
  }

  // MARK: git

  /// Every work tree's GitHub remote and the owner's commits, 8 at a time; trees without a GitHub remote drop out.
  static func inspect(_ trees: [String], git: String, env: [String: String], since: Int) async -> [Repo] {
    await withTaskGroup(of: (Int, Repo?).self) { group in
      var next = 0
      var found: [Int: Repo] = [:]
      while next < min(8, trees.count) {
        let i = next
        group.addTask { (i, await info(trees[i], git: git, env: env, since: since)) }
        next += 1
      }
      for await (i, r) in group {
        if let r { found[i] = r }
        if next < trees.count {
          let j = next
          group.addTask { (j, await info(trees[j], git: git, env: env, since: since)) }
          next += 1
        }
      }
      return (0..<trees.count).compactMap { found[$0] }
    }
  }

  /// One work tree: its GitHub remote (origin first), the owner's commits since `since` (none without a user.email:
  /// an empty --author would match everyone), the newest commit's time.
  static func info(_ dir: String, git: String, env: [String: String], since: Int) async -> Repo? {
    guard let remotes = await run(git, dir, ["config", "--get-regexp", #"^remote\..*\.url$"#], env), let url = pickRemote(remotes) else { return nil }
    let email = jsTrim(await run(git, dir, ["config", "user.email"], env) ?? "")
    var commits = 0
    if !email.isEmpty, let out = await run(git, dir, ["log", "--all", "-F", "--author=\(email)", "--since=@\(since)", "--format=%ct"], env) {
      commits = jsSplit(out, "\n").filter { !jsTrim($0).isEmpty }.count
    }
    let last = Int(jsTrim(await run(git, dir, ["log", "-1", "--all", "--format=%ct"], env) ?? "")) ?? 0
    return Repo(url: url, localPath: dir, commits: commits, lastCommit: last)
  }

  /// A git call's stdout when it exits 0 in time.
  static func run(_ git: String, _ dir: String, _ args: [String], _ env: [String: String]) async -> String? {
    let spec = ProcessSpec(git, ["-C", dir] + args, environment: env, cwd: dir, timeout: .seconds(10), killGrace: .seconds(1))
    guard let r = try? await ProcessRunner.run(spec), !r.timedOut, r.exitCode == 0 else { return nil }
    return r.stdoutText
  }

  /// `git config --get-regexp '^remote\..*\.url$'` lines → the origin's GitHub URL, else the first GitHub one.
  static func pickRemote(_ out: String) -> String? {
    var found: [(name: String, url: String)] = []
    for line in jsSplit(out, "\n") {
      let t = jsTrim(line)
      let sp = jsIndexOf(t, " ")
      guard sp > 0 else { continue }
      let key = jsSlice(t, 0, sp)
      guard jsStartsWith(key, "remote."), jsEndsWith(key, ".url"), let url = githubURL(jsSlice(t, sp + 1)) else { continue }
      found.append((jsSlice(key, 7, jsLength(key) - 4), url))
    }
    return (found.first { $0.name == "origin" } ?? found.first)?.url
  }

  private static let urlLike = JSRegex(#"^(?:https?|ssh|git|git\+ssh|ssh\+git)://(?:[^@/\s]+@)?([^/:\s]+)(?::\d+)?/(.+)$"#)
  private static let scpLike = JSRegex(#"^(?:[^@/\s]+@)?([^:/\s]+):(?!/)(.+)$"#)
  private static let ownerRepo = JSRegex(#"^([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)$"#)
  private static let trailingSlashes = JSRegex(#"/+$"#)

  /// A GitHub remote (https, ssh, scp-like `git@github.com:o/r.git`, git://; an ssh alias `github.com-<x>`) as
  /// https://github.com/<owner>/<repo>; nil for any other host or shape. Credentials in the URL are dropped.
  static func githubURL(_ raw: String) -> String? {
    let s = jsTrim(raw)
    guard let m = urlLike.exec(s) ?? scpLike.exec(s), let host = m[1].map(jsToLowerCase), let rawPath = m[2] else { return nil }
    guard ["github.com", "www.github.com", "ssh.github.com"].contains(host) || jsStartsWith(host, "github.com-") else { return nil }
    var path = trailingSlashes.replace(rawPath, with: "")
    if jsEndsWith(path, ".git") { path = jsSlice(path, 0, jsLength(path) - 4) }
    guard let p = ownerRepo.exec(path), let owner = p[1], let repo = p[2], ![".", ".."].contains(owner), ![".", ".."].contains(repo) else { return nil }
    return "https://github.com/\(owner)/\(repo)"
  }

  // MARK: ranking

  /// One per URL (case-insensitive: the clone with the most own commits, then the newest, then the shortest path);
  /// most own commits first, then the newest; 12 listed, the top 5 with own commits suggested.
  static func rank(_ all: [Repo]) -> [Repo] {
    var best: [String: Repo] = [:]
    var order: [String] = []
    for r in all {
      let k = jsToLowerCase(r.url)
      if let b = best[k] {
        if better(r, than: b) { best[k] = r }
      } else {
        best[k] = r
        order.append(k)
      }
    }
    let sorted = order.compactMap { best[$0] }.sorted { a, b in
      if a.commits != b.commits { return a.commits > b.commits }
      if a.lastCommit != b.lastCommit { return a.lastCommit > b.lastCommit }
      return jsCompare(a.url, b.url) < 0
    }
    return Array(sorted.prefix(maxListed)).enumerated().map { i, r in
      var r = r
      r.suggested = i < maxSuggested && r.commits > 0
      return r
    }
  }

  static func better(_ a: Repo, than b: Repo) -> Bool {
    if a.commits != b.commits { return a.commits > b.commits }
    if a.lastCommit != b.lastCommit { return a.lastCommit > b.lastCommit }
    return jsLength(a.localPath) < jsLength(b.localPath)
  }
}
