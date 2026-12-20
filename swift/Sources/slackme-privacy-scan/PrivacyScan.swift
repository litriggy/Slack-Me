import Darwin
import Foundation
import JSCompat
import SlackMeKit

// Release gate: nothing of the owner's may ship in the shared app, and nothing of the owner's or the organisation's
// may be pushed to the public repository.
//
// Scans every file of a folder (a staged release: the app, binaries included, and the guide next to it; or the tree a
// push publishes) for the owner's identifiers, which it reads from an install's config and .env (it holds no list
// itself). Checks file contents, file names and symlink targets. Prints only the rule and the file, never the matched
// value. Exit 1 on any finding; exit 2 when it cannot load what it needs (a gate that knows nothing must not pass).
//
//   slackme-privacy-scan dist/SlackMe         a release: the app + guide (release/build.sh, step 7)
//   slackme-privacy-scan --public <tree>      the tree a push publishes (release/pre-push.sh)
//
// The install is SLACKME_DATA_ROOT, else this checkout's. --public is stricter: every file counts as our own (shapes
// apply everywhere), and organisation identifiers are denied too: the local-only organisation denylist (required:
// $SLACKME_ORG_DENYLIST, else private/org-denylist.txt in the install's data folder) plus what the install knows —
// channel names, repos, people's names (digest buffer and decision log), the principal's role, contract addresses in
// its wording file, skills and knowledge guides. The repository being published is one of the install's repos too:
// SLACKME_PUBLIC_REPO (its URL; release/pre-push.sh passes it) keeps its own name out of the terms. Names the install
// picks up that are not private — a Slack app posting in a watched channel is an "author" too — go in
// org-allowlist.txt beside the denylist, kept by the owner like it: one whole name per line; it drops only names the
// install supplied, never a denylist line. --public findings carry line numbers so they can be fixed.
//
// --terms-digest prints, instead of scanning, each rule's term count and a short hash of its terms (never a term): two
// versions of the scan load the same terms when their digests match.
//
// Matching is JavaScript's (JSCompat): \b is ASCII-only, so an address written right before Korean text is still a
// whole word. Never shipped: release/build.sh copies the app's three binaries by name.

struct Refusal: Error {
  let message: String
  init(_ message: String) { self.message = message }
}

/// One rule: what it is called and the terms it looks for.
struct Rule {
  let id: String
  let terms: [String]
  let caseless: Bool
}

/// Everything the scan looks for, loaded from the install.
struct Terms {
  var rules: [Rule]
  /// --public: the organisation's patterns and short names (whole words), tested line by line.
  var orgPatterns: [JSRegex]
  var publicDevKeys: Int
  var skippedShort: Int
  /// Names the install supplied that the owner's org-allowlist.txt says are not private.
  var notPrivate: Int
}

enum PrivacyScan {
  static func main(_ args: [String]) -> Int32 {
    do {
      return try run(args)
    } catch let r as Refusal {
      FileHandle.standardError.write(Data((r.message + "\n").utf8))
      return 2
    } catch {
      FileHandle.standardError.write(Data("privacy-scan: \(error) — refusing to pass\n".utf8))
      return 2
    }
  }

  static func run(_ args: [String]) throws -> Int32 {
    let isPublic = args.contains("--public")
    let cwd = JSPath.currentDirectory()
    guard let target = args.first(where: { !jsStartsWith($0, "--") }), FS.exists(JSPath.resolve([target], cwd: cwd)) else {
      throw Refusal("usage: slackme-privacy-scan [--public] [--terms-digest] <release folder | source tree>")
    }
    let base = ProcessInfo.processInfo.environment
    let paths = Paths.resolve(env: base)
    let terms = try load(isPublic: isPublic, paths: paths, env: BotEnv.load(paths: paths, base: base), home: homeDir(base), cwd: cwd)
    if args.contains("--terms-digest") {
      for r in terms.rules { print("terms-digest \(r.id) \(r.terms.count) \(digest(r.terms))") }
      print("terms-digest org-patterns \(terms.orgPatterns.count) \(digest(terms.orgPatterns.map { "/\($0.source)/\($0.flags)" }))")
      print("terms-digest public-dev-keys \(terms.publicDevKeys) too-short \(terms.skippedShort) not-private \(terms.notPrivate)")
      return 0
    }
    let scan = Scan(isPublic: isPublic, terms: terms)
    try scan.walk(Array(JSPath.resolve([target], cwd: cwd).utf8), [])
    return scan.report(terms)
  }

  // MARK: - what to look for

  static func load(isPublic: Bool, paths: Paths, env: BotEnv, home: String, cwd: String) throws -> Terms {
    // This install's own data, if there is one. Without it (someone building from a fresh clone) only the shape checks
    // run — except --public, the owner's publishing gate, which must know what to look for.
    let hasInstall = FS.exists(paths.configFile)
    if !hasInstall && isPublic { throw Refusal("privacy-scan: --public needs this install's config — refusing to pass") }
    var raw: JSONValue = .object([:])
    if hasInstall {
      do { _ = try ConfigLoader.load(file: paths.configFile) } catch {
        throw Refusal("privacy-scan: this install's config does not load (\(error)) — refusing to pass")
      }
      // Read as plain JSON too: blocks the schema does not own (mcpServers, older keys) are read as they are written.
      raw = try JSONParser.parse(try FS.readText(paths.configFile))
    }
    let servers: [JSONValue] = (raw["mcpServers"]?.objectValue?.values ?? raw["mcpServers"]?.arrayValue ?? []).filter { $0.objectValue != nil }

    var slackIds = Unique()
    let slackId = JSRegex("\\b[UCDGWT]0[A-Z0-9]{7,11}\\b", "g")
    func collect(_ v: JSONValue) {
      switch v {
      case let .string(s): for m in slackId.allMatches(in: s) { slackIds.add(m.value) }
      case let .object(o): for (k, x) in o { collect(.string(k)); collect(x) }
      case let .array(a): for x in a { collect(x) }
      default: break
      }
    }
    collect(raw)
    if let a = env["APPROVER_USER_ID"], !a.isEmpty { slackIds.add(a) }

    // Where the MCP servers reach: the URL hosts in their args and env, and the value after a --host argument.
    let url = JSRegex("https?:\\/\\/[^\\s,\"']+", "g")
    var mcpPlaces: [String] = []
    for s in servers {
      let args = strings(s["args"])
      let envValues = (s["env"]?.objectValue?.values ?? s["env"]?.arrayValue ?? []).map { jsToString($0) }
      mcpPlaces += args.indices.compactMap { i in args[i] == "--host" && i + 1 < args.count ? args[i + 1] : nil }
      mcpPlaces += (args + envValues).flatMap { v in url.allMatches(in: v).map { urlHost($0.value) } }
    }
    // The values behind the MCP servers' secretEnv names: a key file's content when the value is a file path, else the
    // value itself when it is long enough to be one.
    var secretNames = Unique()
    for s in servers { for n in strings(s["secretEnv"]) { secretNames.add(n) } }
    let filePath = JSRegex("^(\\/|~\\/)")
    var mcpSecrets: [String] = []
    for name in secretNames.items {
      let v = jsTrim(env[name] ?? "")
      if v.isEmpty { continue }
      if !filePath.test(v) {
        if jsLength(v) >= 16 { mcpSecrets.append(v) }
      } else if let text = try? FS.readText(expandHome(v, home: home)) {
        mcpSecrets.append(jsTrim(text))
      }  // else: no key file on this Mac (yet)
    }
    let secrets = hasInstall ? Egress.knownSecrets(env: env, secretFileEnvs: [], home: home) + mcpSecrets : []
    let publicKeys = secrets.filter(isPublicDevKey)
    let privateTerms = hasInstall ? Egress.privateTerms(env: env) : []

    var skippedShort = 0
    func rule(_ id: String, _ terms: [String], caseless: Bool) -> Rule {
      var all = Unique()
      for t in terms.map(jsTrim) where !t.isEmpty { all.add(t) }
      skippedShort += all.items.filter { !usable($0) }.count
      return Rule(id: id, terms: forms(all.items.filter(usable)), caseless: caseless)
    }
    let user = userName(), fullName = fullUserName()
    var rules = [
      rule("owner-name", hasInstall ? [str(raw["principal"]?["name"]), env["APPROVER_NAME"] ?? "", user, fullName] : [user, fullName], caseless: true),
      rule("owner-home", [home], caseless: false),
      rule("slack-id", slackIds.items, caseless: false),
      rule("slack-workspace", [urlHost(raw["slack"]?["workspaceUrl"]?.stringValue)], caseless: true),
      rule(
        "private-place",
        [str(raw["ops"]?["host"]), urlHost(raw["chain"]?["rpcUrl"]?.stringValue), urlHost(raw["chain"]?["explorerUrl"]?.stringValue)] + mcpPlaces
          + [str(raw["review"]?["site"]?["slug"]), str(raw["review"]?["site"]?["url"])]
          + [str(raw["review"]?["doc"]?["id"]), str(raw["review"]?["doc"]?["bodyId"]), str(raw["review"]?["doc"]?["url"])],
        caseless: true
      ),
      rule("private-term", privateTerms, caseless: true),
      rule("secret-value", secrets.filter { s in !publicKeys.contains { jsStrictEquals($0, s) } }, caseless: false),
    ]

    var orgPatterns: [JSRegex] = []
    var notPrivate = 0
    if isPublic {
      // The organisation's own denylist is never part of the repository: SLACKME_ORG_DENYLIST names it, else it is
      // private/org-denylist.txt in the install's data folder, with the rest of its private data.
      let named = env["SLACKME_ORG_DENYLIST"] ?? ""
      let denyFile = named.isEmpty ? JSPath.join(paths.dataRoot, "private", "org-denylist.txt") : JSPath.resolve([named], cwd: cwd)
      guard FS.exists(denyFile) else {
        throw Refusal("privacy-scan: no organisation denylist (SLACKME_ORG_DENYLIST, or private/org-denylist.txt in the data folder) — refusing to pass a public tree")
      }
      var plain: [String] = []
      for (i, line) in jsSplit(try FS.readText(denyFile), "\n").map(jsTrim).enumerated() where !line.isEmpty && !jsStartsWith(line, "#") {
        let (source, flags): (String?, String) =
          jsStartsWith(line, "re:") ? (jsSlice(line, 3), "") : jsStartsWith(line, "rei:") ? (jsSlice(line, 4), "i") : (nil, "")
        guard let source else {
          plain.append(line)
          continue
        }
        do { orgPatterns.append(try JSRegex(compiling: source, flags)) } catch {
          throw Refusal("privacy-scan: denylist line \(i + 1) is not a pattern this scan can run — refusing to pass a public tree")
        }
      }
      var fromInstall: [String] = []
      for n in raw["trigger"]?["channelNames"]?.objectValue?.values ?? [] { fromInstall.append(jsToString(n)) }
      // The repository being published (SLACKME_PUBLIC_REPO: its origin URL) is not private, whatever lists it.
      let publicRepo = JSRegex("github\\.com[/:]([^/\\s]+\\/[^/\\s]+?)(?:\\.git)?\\/?$", "i").exec(env["SLACKME_PUBLIC_REPO"] ?? "")?[1].map(jsToLowerCase)
      func isPublicRepo(_ slug: String) -> Bool { publicRepo.map { jsStrictEquals(jsToLowerCase(slug), $0) } ?? false }
      for r in raw["repos"]?.arrayValue ?? [] {
        guard let slug = r["slug"]?.stringValue else { continue }
        if !isPublicRepo(slug) { fromInstall += [slug, str(r["name"]), jsSplit(slug, "/")[0]] }
      }
      for r in strings(raw["review"]?["repos"]) {
        let slug = JSRegex("\\/\\*$").replace(r, with: "")
        if !isPublicRepo(slug) { fromInstall.append(slug) }
      }
      for a in raw["knowledge"]?["teamAuthors"]?.arrayValue ?? [] { fromInstall.append(str(a)) }
      // 진행 현황's people and the projects' members ("이름: 별칭, 별칭"): every name and spelling; the projects' names
      // and channels.
      let projects = raw["projects"]?.arrayValue ?? []
      for p in strings(raw["workStatus"]?["people"]) + projects.flatMap({ strings($0["members"]) }) {
        fromInstall += p.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).flatMap { $0.split(separator: ",") }
          .map { jsTrim(String($0)) }.filter { !$0.isEmpty }
      }
      for p in projects { fromInstall += [str(p["name"])] + strings(p["channels"]) }
      // The role identifies the owner; the decision patterns are generic phrases ("hunt adversarial paths") that
      // legitimately appear in prompts, so they are not matched one by one.
      fromInstall += [str(raw["principal"]?["role"]), str(raw["principal"]?["roleShort"])]
      func readJSON(_ f: String) -> JSONValue? { (try? FS.readText(f)).flatMap { try? JSONParser.parse($0) } }
      for j in readJSON(JSPath.join(paths.stateDir, "reviews.json"))?["jobs"]?.arrayValue ?? [] where jsTruthy(j["repo"]) {
        let repo = jsToString(j["repo"])
        if !isPublicRepo(repo) { fromInstall += [repo, jsSplit(repo, "/")[0]] }
      }
      for list in readJSON(JSPath.join(paths.stateDir, "poll.json"))?["digestBuffer"]?.objectValue?.values ?? [] {
        for e in list.arrayValue ?? [] where jsTruthy(e["author"]) { fromInstall.append(jsToString(e["author"])) }
      }
      if let decisions = try? FS.readText(JSPath.join(paths.knowledgeDir, "decisions.md")) {
        for m in JSRegex(" — ([^·\\n]{2,40}?) · #([\\w-]{3,60})", "g").allMatches(in: decisions) { fromInstall += [m[1] ?? "", m[2] ?? ""] }
      }
      // 진행 현황's people and the spellings it could not name (PR authors and reviewers need not be in the decisions log).
      let status = readJSON(JSPath.join(paths.stateDir, "work-status.json"))
      for p in (status?["people"]?.arrayValue ?? []) + (status?["unregistered"]?.arrayValue ?? []) where jsTruthy(p["name"]) {
        fromInstall.append(jsToString(p["name"]))
      }
      // Contract addresses this install's wording, skills and knowledge guides name (placeholders such as 0x1111…1111
      // are not identifiers).
      var named0x = try RawFS.walkFiles(Array(JSPath.join(JSPath.dirname(paths.configFile), "wording.json").utf8))
      named0x += try RawFS.walkFiles(Array(JSPath.join(paths.workspace, ".claude", "skills").utf8))
      let guides = Array(paths.knowledgeDir.utf8)
      if FS.exists(paths.knowledgeDir) {
        for name in try RawFS.list(guides) where name.count > 3 && Array(name.suffix(3)) == Array(".md".utf8) {
          if RawFS.kind(guides + [0x2F] + name, follow: false) == .file { named0x.append(guides + [0x2F] + name) }
        }
      }
      let address = JSRegex("0x[0-9a-fA-F]{40}\\b", "g"), placeholder = JSRegex("^0x(.)\\1{39}$", "i")
      for f in named0x {
        let text = String(decoding: try RawFS.read(f), as: UTF8.self)
        for m in address.allMatches(in: text) where !placeholder.test(m.value) { fromInstall.append(m.value) }
      }
      // Names the install supplied that are not private: whole names, compared as the rule compares them (ASCII ignoring
      // case), before short names become patterns. Never a denylist line.
      let allowFile = JSPath.join(JSPath.dirname(denyFile), "org-allowlist.txt")
      var allowed = Set<[UInt8]>()
      if FS.exists(allowFile) {
        for line in jsSplit(try FS.readText(allowFile), "\n").map(jsTrim) where !line.isEmpty && !jsStartsWith(line, "#") { allowed.insert(sameName(line)) }
      }
      var dropped = Set<[UInt8]>()
      let kept = fromInstall.map(jsTrim).filter { t in
        guard allowed.contains(sameName(t)) else { return true }
        dropped.insert(sameName(t))
        return false
      }
      notPrivate = dropped.count
      // Short ASCII names as whole words (case-sensitive), everything else as substrings like the owner rules.
      var org: [String] = []
      for t in (plain + kept).map(jsTrim) where !t.isEmpty {
        if ascii(t) && jsLength(t) < 4 {
          if jsLength(t) >= 2 { orgPatterns.append(try JSRegex(compiling: "\\b\(escapeRegex(t))\\b")) }
        } else {
          org.append(t)
        }
      }
      rules.append(Rule(id: "org-term", terms: forms(org.filter(usable)), caseless: true))
      if rules[rules.count - 1].terms.count < 10 { throw Refusal("privacy-scan: too few organisation terms loaded — refusing to pass a public tree") }
    }

    // The gate must actually know what to look for: an empty .env (or a broken one) must not pass.
    func count(_ id: String) -> Int { rules.first { $0.id == id }?.terms.count ?? 0 }
    var missing: [String] = []
    if hasInstall {
      if (env["APPROVER_USER_ID"] ?? "").isEmpty { missing.append("APPROVER_USER_ID") }
      if (env["APPROVER_NAME"] ?? "").isEmpty && !jsTruthy(raw["principal"]?["name"]) { missing.append("owner name") }
      if count("slack-id") == 0 { missing.append("Slack ids") }
      if env["PRIVATE_TERMS"] == nil {
        missing.append("PRIVATE_TERMS")
      } else if !privateTerms.isEmpty && count("private-term") == 0 {
        missing.append("private terms (all too short to scan)")
      }
      if secrets.isEmpty { missing.append("secret values") }
    } else {
      print("privacy-scan: no install data in this checkout — only the shape checks run")
    }
    if !missing.isEmpty { throw Refusal("privacy-scan: could not load \(missing.joined(separator: ", ")) from this install — refusing to pass") }
    return Terms(rules: rules, orgPatterns: orgPatterns, publicDevKeys: publicKeys.count, skippedShort: skippedShort, notPrivate: notPrivate)
  }

  /// Anvil / Hardhat default dev accounts 0–9 are public (every local Ethereum dev chain prints them), so they are not
  /// secrets. Kept as short sha256 prefixes, so no key-shaped text sits in this file.
  static let publicDevKeyHashes: Set<String> = [
    "bc1a50966c9e6486", "8335c55334821eef", "b26ab6529d20ebeb", "64034b44c579b335", "4d3e46eec8244d1d", "0aedba9d586f34f9",
    "28e543d3753fc9d1", "f070994a85994785", "38e69fdd19aefeb4", "967f21586cdf1248",
  ]
  static func isPublicDevKey(_ v: String) -> Bool {
    publicDevKeyHashes.contains(String(sha256Hex(jsToLowerCase(jsStartsWith(v, "0x") ? jsSlice(v, 2) : v)).prefix(16)))
  }

  /// What two names are compared by in org-allowlist.txt: ASCII ignoring case (as the rule matches it), else the NFC form.
  static func sameName(_ t: String) -> [UInt8] { Array((ascii(t) ? jsToLowerCase(t) : t.precomposedStringWithCanonicalMapping).utf8) }
  /// Printable ASCII only.
  static func ascii(_ s: String) -> Bool { s.utf16.allSatisfy { $0 >= 0x20 && $0 <= 0x7E } }
  /// ASCII terms need 4+ characters (shorter ones match everywhere); others (e.g. a Korean name) 2+.
  static func usable(_ t: String) -> Bool { jsLength(t) >= (ascii(t) ? 4 : 2) }
  /// Non-ASCII terms in both Unicode forms (macOS file names and some tools write NFD).
  static func forms(_ terms: [String]) -> [String] {
    var out = Unique()
    for t in terms {
      if ascii(t) {
        out.add(t)
      } else {
        out.add(t.precomposedStringWithCanonicalMapping)
        out.add(t.decomposedStringWithCanonicalMapping)
      }
    }
    return out.items
  }
  static func escapeRegex(_ s: String) -> String { JSRegex("[.*+?^${}()|[\\]\\\\]", "g").replace(s, with: "\\$&") }
  static func digest(_ items: [String]) -> String { String(sha256Hex(items.jsSorted().joined(separator: "\n")).prefix(12)) }
  /// `String(x ?? "")`.
  static func str(_ v: JSONValue?) -> String { v == nil || v!.isNull ? "" : jsToString(v) }
  static func strings(_ v: JSONValue?) -> [String] { v?.arrayValue?.compactMap(\.stringValue) ?? [] }

  /// The URL's host as JavaScript's `new URL(u).host` gives it (with a port that is not the scheme's own), "" when it
  /// does not parse.
  static func urlHost(_ u: String?) -> String {
    guard let u, let c = URLComponents(string: jsTrim(u)), let scheme = c.scheme?.lowercased(), var host = c.percentEncodedHost, !host.isEmpty else {
      return ""
    }
    let defaultPorts = ["http": 80, "https": 443, "ws": 80, "wss": 443, "ftp": 21]
    if defaultPorts[scheme] != nil || scheme == "file" { host = jsToLowerCase(host) }
    if let port = c.port, defaultPorts[scheme] != port { host += ":\(port)" }
    return host
  }

  /// os.homedir(): $HOME, else the account's.
  static func homeDir(_ env: [String: String]) -> String {
    if let h = env["HOME"], !h.isEmpty { return h }
    guard let pw = getpwuid(geteuid()) else { return NSHomeDirectory() }
    return String(cString: pw.pointee.pw_dir)
  }
  static func userName() -> String {
    guard let pw = getpwuid(geteuid()) else { return "" }
    return String(cString: pw.pointee.pw_name)
  }
  /// The account's full name (`id -F`), "" when there is none.
  static func fullUserName() -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/id")
    p.arguments = ["-F"]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return "" }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return p.terminationStatus == 0 ? jsTrim(String(decoding: data, as: UTF8.self)) : ""
  }
}

/// Strings in first-seen order, each once (by its exact code units: an NFC and an NFD spelling are two).
struct Unique {
  private(set) var items: [String] = []
  private var seen = Set<[UInt8]>()
  mutating func add(_ s: String) { if seen.insert(Array(s.utf8)).inserted { items.append(s) } }
}

// MARK: - scanning

final class Scan {
  struct Needle {
    let text: String
    /// What is searched for: the term's UTF-8, lowercased when the rule ignores case and the term is ASCII.
    let bytes: [UInt8]
    let caseless: Bool
  }

  let isPublic: Bool
  let rules: [(id: String, needles: [Needle])]
  let orgPatterns: [JSRegex]
  private(set) var files = 0
  private var findings: [String: Set<JSKey>] = [:]
  private var order: [String] = []

  /// Placeholder and public no-reply addresses are not anyone's e-mail (publicEmail).
  static let email = JSRegex("[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)*\\.[A-Za-z]{2,}", "g")
  /// Id shapes; test fixtures use obviously fake ids (…FAKE…), which no real Slack id contains. Each with the text a
  /// match must contain: a file without any of it is not searched (the regex engine is slow on megabytes of binary).
  static let idShapes: [(id: String, re: JSRegex, needs: [[UInt8]])] = [
    ("slack-id-shape", JSRegex("\\b[UW]0[A-Z0-9]{8,10}\\b", "g"), ["U0", "W0"].map { Array($0.utf8) }),
    ("slack-team-shape", JSRegex("\\bT0[A-Z0-9]{7,11}\\b", "g"), [Array("T0".utf8)]),
    (
      "token-shape",
      JSRegex(
        "xox[abprse]-[A-Za-z0-9-]{10,}|sk-ant-[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{20,}|-----BEGIN [A-Z ]*PRIVATE KEY-----[\\s\\S]{0,80}",
        "g"
      ),
      ["xox", "sk-ant-", "ghp_", "github_pat_", "-----BEGIN "].map { Array($0.utf8) }
    ),
  ]
  /// Placeholder domains, public no-reply addresses, git's SSH user (git@host:owner/repo) and fixtures (…fake…@).
  static let publicEmail = JSRegex("@(example\\.(com|org|net)|users\\.noreply\\.github\\.com)$|^noreply@anthropic\\.com$|^git@|^[^@]*fake[^@]*@", "i")
  /// Enterprise Grid hosts put the org's label in front of "enterprise": there that label names the workspace.
  static let slackHost = JSRegex("\\b(?:([a-z0-9-]+)\\.)?([a-z0-9-]+)\\.slack\\.com\\b", "gi")
  /// Test fixtures' workspaces (example…, …fake…), placeholders like the …FAKE… ids.
  static let fixtureLabel = JSRegex("^example|fake")
  /// Slack's own hosts; any other <name>.slack.com in our files is somebody's workspace.
  static let slackHosts: Set<String> = [
    "app", "api", "files", "hooks", "www", "status", "edgeapi", "slack-files", "slack-imgs", "a", "ca", "wss-primary", "wss-backup",
    "example", "x", "xxx", "team", "workspace",
  ]

  init(isPublic: Bool, terms: Terms) {
    self.isPublic = isPublic
    let rules = terms.rules.map { r in
      (id: r.id, needles: r.terms.map { t in
        let caseless = r.caseless && PrivacyScan.ascii(t)
        return Needle(text: t, bytes: Array((caseless ? jsToLowerCase(t) : t).utf8), caseless: caseless)
      })
    }
    self.rules = rules
    orgPatterns = terms.orgPatterns
  }

  private func hit(_ rule: String, _ rel: String) {
    if findings[rule] == nil {
      findings[rule] = []
      order.append(rule)
    }
    findings[rule]!.insert(JSKey(rel))
  }

  /// Every entry under `dir`, in byte order of the names (a stable report).
  func walk(_ dir: RawPath, _ relDir: RawPath) throws {
    for name in try RawFS.list(dir) {
      let p = dir + [0x2F] + name
      let relBytes = relDir.isEmpty ? name : relDir + [0x2F] + name
      let rel = String(decoding: relBytes, as: UTF8.self)
      scan(name, "\(rel) (file name)", thirdParty: false)
      switch RawFS.kind(p, follow: false) {
      case .symlink:
        let target = try RawFS.readLink(p)
        if target.first == 0x2F { hit("absolute-symlink", rel) }
        scan(target, "\(rel) (link target)", thirdParty: false)
      case .directory:
        try walk(p, relBytes)
      default:
        files += 1
        let thirdParty = jsSplit(rel, "/").contains("vendor")
        if jsEndsWith(rel, ".map") { hit("source-map", rel) }
        scan(try RawFS.read(p), rel, thirdParty: thirdParty)
      }
    }
  }

  func scan(_ buf: [UInt8], _ rel: String, thirdParty: Bool) {
    let isText = memchr(buf, 0, buf.count) == nil
    var cachedLines: [String]?
    func lines() -> [String] {
      if let l = cachedLines { return l }
      let l = jsSplit(String(decoding: buf, as: UTF8.self), "\n")
      cachedLines = l
      return l
    }
    if isPublic && !orgPatterns.isEmpty && isText {
      for (i, l) in lines().enumerated() { for re in orgPatterns where re.test(l) { hit("org-term", "\(rel):\(i + 1)") } }
    }
    // Caseless terms are printable ASCII: matching them in a copy with A–Z lowered is matching ignoring case.
    let lowered = buf.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 0x20 : $0 }
    for (id, needles) in rules {
      for n in needles where has(n.caseless ? lowered : buf, n.bytes) {
        // --public: point at the line (text files) so it can be fixed.
        let at = isPublic && isText && !buf.isEmpty
          ? lines().firstIndex { n.caseless ? jsIncludes(jsToLowerCase($0), jsToLowerCase(n.text)) : jsIncludes($0, n.text) } : nil
        hit(id, at.map { "\(rel):\($0 + 1)" } ?? rel)
      }
    }
    // Shapes (e-mail addresses only outside vendor/), matched one character per byte.
    var cachedText: String?
    func text() -> String {
      if let t = cachedText { return t }
      let t = String(bytes: buf, encoding: .isoLatin1) ?? ""
      cachedText = t
      return t
    }
    if !thirdParty && hasPrivateEmail(buf) { hit("email", rel) }
    if has(lowered, Array(".slack.com".utf8)) {
      for m in Scan.slackHost.allMatches(in: text()) {
        let org = m[1] ?? "", name = m[2] ?? ""
        let label = jsToLowerCase(jsToLowerCase(name) == "enterprise" && !org.isEmpty ? org : name)
        if !Scan.slackHosts.contains(label) && !Scan.fixtureLabel.test(label) { hit("slack-workspace-shape", rel) }
      }
    }
    for shape in Scan.idShapes where shape.needs.contains(where: { has(buf, $0) }) {
      for m in shape.re.allMatches(in: text()) where !jsIncludes(m.value, "FAKE") { hit(shape.id, rel) }
    }
  }

  func report(_ terms: Terms) -> Int32 {
    var counts = rules.map { "\($0.id) \($0.needles.count)" }.joined(separator: " · ")
    if terms.publicDevKeys > 0 { counts += " (public dev keys skipped: \(terms.publicDevKeys))" }
    if terms.skippedShort > 0 { counts += " (too short to scan: \(terms.skippedShort))" }
    if terms.notPrivate > 0 { counts += " (not private: \(terms.notPrivate))" }
    print("privacy-scan: \(files) files · terms: \(counts)")
    if findings.isEmpty {
      print("privacy-scan: clean")
      return 0
    }
    var total = 0
    for rule in order {
      let rels = findings[rule]!.map(\.string).jsSorted()
      total += rels.count
      for rel in rels { print("  \(rule)\t\(rel)") }
    }
    print("privacy-scan: \(total) finding(s) — not releasable")
    return 1
  }

  /// An address that is not a placeholder or a public no-reply one. An address is made of [A-Za-z0-9._%+@-] only, so
  /// the stretch of those around each "@" is searched, not the whole file: the same matches (the pattern looks at
  /// nothing but what it matches), without the regex engine crawling megabytes of binary.
  private func hasPrivateEmail(_ buf: [UInt8]) -> Bool {
    buf.withUnsafeBufferPointer { b in
      guard let base = b.baseAddress else { return false }
      var from = 0
      while from < b.count, let p = memchr(base + from, 0x40, b.count - from) {
        let at = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(p))
        var start = at, end = at + 1
        while start > from && Scan.addressByte[Int(b[start - 1])] { start -= 1 }
        while end < b.count && Scan.addressByte[Int(b[end])] { end += 1 }
        let stretch = String(decoding: b[start..<end], as: UTF8.self)
        if Scan.email.allMatches(in: stretch).contains(where: { !Scan.publicEmail.test($0.value) }) { return true }
        from = end
      }
      return false
    }
  }
  static let addressByte: [Bool] = (0..<256).map { c in
    (0x30...0x39).contains(c) || (0x41...0x5A).contains(c) || (0x61...0x7A).contains(c) || Array("._%+@-".utf8).contains(UInt8(c))
  }

  private func has(_ hay: [UInt8], _ needle: [UInt8]) -> Bool {
    guard !needle.isEmpty else { return true }
    guard hay.count >= needle.count else { return false }
    return hay.withUnsafeBytes { h in needle.withUnsafeBytes { n in memmem(h.baseAddress!, h.count, n.baseAddress!, n.count) != nil } }
  }
}

// MARK: - files, by their bytes

/// A path as the file system has it: raw bytes (a name need not be UTF-8, nor in one Unicode form).
typealias RawPath = [UInt8]

enum RawFS {
  enum Kind { case file, directory, symlink, other, missing }

  static func withCPath<T>(_ p: RawPath, _ body: (UnsafePointer<CChar>) -> T) -> T {
    (p + [0]).withUnsafeBufferPointer { b in b.baseAddress!.withMemoryRebound(to: CChar.self, capacity: b.count) { body($0) } }
  }

  static func failure(_ what: String, _ p: RawPath) -> Refusal {
    Refusal("privacy-scan: cannot \(what) \(String(decoding: p, as: UTF8.self)): \(String(cString: strerror(errno))) — refusing to pass")
  }

  static func kind(_ p: RawPath, follow: Bool) -> Kind {
    var st = stat()
    guard withCPath(p, { follow ? stat($0, &st) : lstat($0, &st) }) == 0 else { return .missing }
    switch st.st_mode & S_IFMT {
    case S_IFREG: return .file
    case S_IFDIR: return .directory
    case S_IFLNK: return .symlink
    default: return .other
    }
  }

  /// A folder's names, sorted by their bytes.
  static func list(_ dir: RawPath) throws -> [RawPath] {
    guard let d = withCPath(dir, { opendir($0) }) else { throw failure("read the folder", dir) }
    defer { closedir(d) }
    var names: [RawPath] = []
    while let e = readdir(d) {
      let count = Int(e.pointee.d_namlen)
      let name: RawPath = withUnsafeBytes(of: e.pointee.d_name) { Array($0.prefix(count)) }
      if name != [0x2E] && name != [0x2E, 0x2E] { names.append(name) }
    }
    return names.sorted { $0.lexicographicallyPrecedes($1) }
  }

  static func read(_ p: RawPath) throws -> [UInt8] {
    let fd = withCPath(p) { open($0, O_RDONLY) }
    guard fd >= 0 else { throw failure("read", p) }
    defer { close(fd) }
    var out: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 1 << 20)
    while true {
      let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
      if n < 0 {
        if errno == EINTR { continue }
        throw failure("read", p)
      }
      if n == 0 { return out }
      out.append(contentsOf: chunk[0..<n])
    }
  }

  static func readLink(_ p: RawPath) throws -> RawPath {
    let size = Int(PATH_MAX) + 1
    var buf = [CChar](repeating: 0, count: size)
    let n = withCPath(p) { readlink($0, &buf, size) }
    guard n >= 0 else { throw failure("read the link", p) }
    return buf[0..<n].map { UInt8(bitPattern: $0) }
  }

  /// A file, or every regular file under a folder (symlinks are not followed); nothing when it does not exist.
  static func walkFiles(_ d: RawPath) throws -> [RawPath] {
    switch kind(d, follow: true) {
    case .missing: return []
    case .file: return [d]
    default:
      var out: [RawPath] = []
      for name in try list(d) {
        let p = d + [0x2F] + name
        if [.file, .directory].contains(kind(p, follow: false)) { out += try walkFiles(p) }
      }
      return out
    }
  }
}
