// slackme-privacy-scan (swift/Sources/slackme-privacy-scan), run the way release/build.sh and release/pre-push.sh run
// it, on a scratch install (the fixture's, with a fake .env and denylist) and a scratch tree. Every planted value is put
// together at run time, so this file carries none of the shapes the scan looks for.
import Foundation
import JSCompat
import SlackMeTesting
import Testing

@Suite("slackme-privacy-scan")
struct PrivacyScanTests {
  static let binary = TestProducts.executable("slackme-privacy-scan")

  /// The owner's token, an address the install's knowledge guide names, and a Korean private term.
  static let token = "xoxp-" + "FAKE-0000-test-value"
  static let address = "0x" + String(repeating: "ab12", count: 10)
  static let koreanTerm = "가짜비밀" + "말"
  static let dotenv = [
    "APPROVER_USER_ID": "U0FAKEOWNER1", "APPROVER_NAME": "Alex Fakeowner", "PRIVATE_TERMS": "fakeproject-zeta,\(koreanTerm)",
    "SLACK_FAKE_TOKEN": token,
  ]
  /// Six names, two patterns and a short name; the fixture install adds its repo, its owner, its role and the address its
  /// knowledge guide names (five more).
  static let denylist = [
    "# the organisation", "fakeorg-alpha", "fakeorg-bravo", "fakeorg-charlie", "fakeorg-delta", "fakeorg-echo", "fakeorg-foxtrot",
    "re:fakeorg-[0-9]{3}", "rei:FAKEORG-ZULU", "FK",
  ]

  struct World {
    let data: TempDataRoot
    let tree: String
    let home: String

    init(dotenv: [String: String] = PrivacyScanTests.dotenv, denylist: [String]? = PrivacyScanTests.denylist) throws {
      data = try TempDataRoot()
      tree = JSPath.join(data.base, "tree")
      home = JSPath.join(data.base, "home")
      try FS.mkdirp(tree)
      try FS.mkdirp(home)
      let root = data.paths.dataRoot
      try FS.writeFile(JSPath.join(root, ".env"), dotenv.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "\n") + "\n")
      if let denylist {
        try FS.mkdirp(JSPath.join(root, "private"))
        try FS.writeFile(JSPath.join(root, "private", "org-denylist.txt"), denylist.joined(separator: "\n") + "\n")
      }
      // A knowledge guide naming an address right before Korean text: JavaScript's \b (ASCII) still ends the word there.
      try FS.mkdirp(JSPath.join(root, "workspace", "knowledge"))
      try FS.writeFile(JSPath.join(root, "workspace", "knowledge", "wallets.md"), "운영 지갑은 \(PrivacyScanTests.address)입니다.\n")
    }

    func write(_ rel: String, _ text: String) throws {
      let p = JSPath.join(tree, rel)
      try FS.mkdirp(JSPath.dirname(p))
      try FS.writeFile(p, text)
    }

    func run(_ args: [String], dataRoot: String? = nil) async throws -> ProcessResult {
      let env = [
        "PATH": "/usr/bin:/bin", "HOME": home, "SLACKME_DATA_ROOT": dataRoot ?? data.paths.dataRoot,
        "SLACKME_PUBLIC_REPO": "https://github.com/example-org/public-repo.git",
      ]
      let binary = try #require(PrivacyScanTests.binary)
      return try await ProcessRunner.run(ProcessSpec(binary, args + [tree], environment: env, timeout: .seconds(120)))
    }
  }

  static func findings(_ r: ProcessResult) -> Set<String> {
    Set(r.stdoutText.split(separator: "\n").filter { $0.hasPrefix("  ") }.map { $0.trimmingCharacters(in: .whitespaces) })
  }

  @Test("a clean tree passes, and the counts say what the scan knew", .enabled(if: binary != nil))
  func clean() async throws {
    let w = try World()
    defer { w.data.remove() }
    try w.write("README.md", "Nothing to see here.\n")
    let r = try await w.run(["--public"])
    #expect(r.exitCode == 0, "\(r.stdoutText) \(r.stderrText)")
    #expect(r.stdoutText.contains("privacy-scan: 1 files · terms: owner-name "), "\(r.stdoutText)")
    #expect(r.stdoutText.contains("· private-term 3 · secret-value 1 · org-term 11\n"), "\(r.stdoutText)")
    #expect(r.stdoutText.hasSuffix("privacy-scan: clean\n"))
  }

  @Test("each rule finds what it is for, with line numbers in --public, and never prints a value", .enabled(if: binary != nil))
  func findsEach() async throws {
    let w = try World()
    defer { w.data.remove() }
    try w.write("notes/plan.md", "# Plan\nPay \(Self.address)님에게 보내기\n")
    try w.write("ids.txt", "channel C0FAKE" + "CHAN1\n")
    try w.write("owner.txt", "Signed: ALEX FAKEOWNER\n")
    try w.write("env.txt", "token=\(Self.token)\nmail someone" + "@" + "corp-mail.io\n")
    try w.write("words.txt", "FKX is not it\nthe FK team\n")
    try w.write("org.txt", "fakeorg-123\nsee fakeorg-ZULU\n")
    try w.write("app.json", "{\"url\": \"https://acme-corp" + ".slack.com\"}\n")
    try w.write("shape.txt", "U0" + "ABCDEFGH1\n")
    try w.write(Self.koreanTerm.decomposedStringWithCanonicalMapping + ".txt", "x\n")
    try FileManager.default.createSymbolicLink(atPath: JSPath.join(w.tree, "link"), withDestinationPath: "/etc/hosts")
    let r = try await w.run(["--public"])
    #expect(r.exitCode == 1, "\(r.stdoutText) \(r.stderrText)")
    #expect(
      Self.findings(r) == [
        "org-term\tnotes/plan.md:2", "slack-id\tids.txt:1", "owner-name\towner.txt:1", "secret-value\tenv.txt:1", "email\tenv.txt",
        "org-term\twords.txt:2", "org-term\torg.txt:1", "org-term\torg.txt:2", "slack-workspace-shape\tapp.json", "slack-id-shape\tshape.txt",
        "private-term\t\(Self.koreanTerm.decomposedStringWithCanonicalMapping).txt (file name):1", "absolute-symlink\tlink",
      ], "\(r.stdoutText)")
    #expect(r.stdoutText.hasSuffix("privacy-scan: 12 finding(s) — not releasable\n"))
    for value in [Self.token, Self.address, "Fakeowner", "fakeorg-alpha", "fakeproject-zeta", "FAKEORG-ZULU"] {
      #expect(!r.stdoutText.contains(value) && !r.stderrText.contains(value), "printed a value")
    }
    // A release folder (no --public): the owner's identifiers and the shapes, without line numbers or the organisation's.
    let release = try await w.run([])
    #expect(release.exitCode == 1)
    #expect(!Self.findings(release).contains { $0.hasPrefix("org-term") } && Self.findings(release).contains("owner-name\towner.txt"))
  }

  @Test("a gate that does not know enough refuses (exit 2)", .enabled(if: binary != nil))
  func refuses() async throws {
    var noOwnerId = Self.dotenv
    noOwnerId["APPROVER_USER_ID"] = nil
    for (world, message) in [
      (try World(denylist: nil), "no organisation denylist"),
      (try World(denylist: ["fakeorg-alpha", "fakeorg-bravo"]), "too few organisation terms"),
      (try World(dotenv: noOwnerId), "could not load APPROVER_USER_ID from this install"),
    ] {
      defer { world.data.remove() }
      let r = try await world.run(["--public"])
      #expect(r.exitCode == 2 && r.stderrText.contains(message), "\(message): \(r.stderrText)")
    }
    // No install at all: a release folder gets the shape checks; a public tree is refused.
    let w = try World()
    defer { w.data.remove() }
    try w.write("token.txt", "xoxb-" + "1234567890abc\n")
    let empty = JSPath.join(w.data.base, "no-install")
    try FS.mkdirp(empty)
    let shapes = try await w.run([], dataRoot: empty)
    #expect(shapes.exitCode == 1 && shapes.stdoutText.contains("only the shape checks run"), "\(shapes.stdoutText)")
    #expect(Self.findings(shapes) == ["token-shape\ttoken.txt"])
    let pub = try await w.run(["--public"], dataRoot: empty)
    #expect(pub.exitCode == 2 && pub.stderrText.contains("--public needs this install's config"))
  }

  @Test("--terms-digest: counts and short hashes, never a term", .enabled(if: binary != nil))
  func digest() async throws {
    let w = try World()
    defer { w.data.remove() }
    let r = try await w.run(["--public", "--terms-digest"])
    #expect(r.exitCode == 0, "\(r.stderrText)")
    let lines = r.stdoutText.split(separator: "\n")
    #expect(lines.allSatisfy { $0.hasPrefix("terms-digest ") } && lines.contains { $0.hasPrefix("terms-digest org-term 11 ") }, "\(r.stdoutText)")
    for value in [Self.token, Self.address, "Fakeowner", "fakeorg-alpha"] { #expect(!r.stdoutText.contains(value)) }
  }
}

@Suite("slackme-privacy-scan: names that are not private")
struct PrivacyScanAllowlistTests {
  /// A Slack app and a person with a two-letter name posted in a watched channel: both are digest "authors".
  static func world(denylist: [String] = PrivacyScanTests.denylist) throws -> PrivacyScanTests.World {
    let w = try PrivacyScanTests.World(denylist: denylist)
    let state = JSPath.join(w.data.paths.dataRoot, "state")
    try FS.mkdirp(state)
    let item = { (author: String) -> JSONValue in ["ts": "1700000000.000100", "author": .string(author), "text": "x", "link": ""] }
    try FS.writeFile(JSPath.join(state, "poll.json"), JSONWriter.stringify(["digestBuffer": ["C0FAKECHAN1": [item("Fakeappbot"), item("Bo")]]]))
    try w.write("notes.txt", "Fakeappbot opened a pull request\nBo said hi\n")
    return w
  }

  static func allow(_ w: PrivacyScanTests.World, _ names: [String]) throws {
    try FS.writeFile(JSPath.join(w.data.paths.dataRoot, "private", "org-allowlist.txt"), (["# not private"] + names).joined(separator: "\n") + "\n")
  }

  @Test("without the list the install's names block; with it they pass, a short one too (no pattern made of it)", .enabled(if: PrivacyScanTests.binary != nil))
  func dropsInstallNames() async throws {
    let w = try Self.world()
    defer { w.data.remove() }
    let blocked = try await w.run(["--public"])
    #expect(blocked.exitCode == 1 && PrivacyScanTests.findings(blocked) == ["org-term\tnotes.txt:1", "org-term\tnotes.txt:2"], "\(blocked.stdoutText)")
    #expect(!blocked.stdoutText.contains("not private"))
    try Self.allow(w, ["fakeappbot", "BO"])
    let passed = try await w.run(["--public"])
    #expect(passed.exitCode == 0 && passed.stdoutText.contains(" (not private: 2)\n"), "\(passed.stdoutText)")
    let digest = try await w.run(["--public", "--terms-digest"])
    #expect(digest.stdoutText.contains("terms-digest org-patterns 3 ") && digest.stdoutText.contains(" not-private 2\n"), "\(digest.stdoutText)")
  }

  @Test("it never drops a denylist line: the same name there still blocks", .enabled(if: PrivacyScanTests.binary != nil))
  func neverTheDenylist() async throws {
    let w = try Self.world(denylist: PrivacyScanTests.denylist + ["Fakeappbot"])
    defer { w.data.remove() }
    try Self.allow(w, ["fakeappbot", "BO"])
    let r = try await w.run(["--public"])
    #expect(r.exitCode == 1 && PrivacyScanTests.findings(r) == ["org-term\tnotes.txt:1"], "\(r.stdoutText)")
  }
}
