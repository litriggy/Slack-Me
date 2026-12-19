// private/knowledge-hub §3.3 (K): `slackme-guard session-start` — the knowledge folder's one-line pointer for a Claude
// Code session in a work project, and silence everywhere else (exit 0, nothing on stdout or stderr, nothing written).
// HubLayout.check refuses every temp dir (they are system folders), so the in-process cases use FAKE /Users/FAKE/…
// paths with INDEX.md's existence and the symlink check injected; each silent case differs from the printing one in one
// condition. The real binary can print only where a usable folder can exist on disk: the build products dir (skipped
// when that is refused too, e.g. a --scratch-path under /tmp).
import Darwin
import Foundation
import SlackMeGuards
import SlackMeTesting
import Testing

private let HOME = "/Users/FAKE"
private let HUB = "/Users/FAKE/SlackMe/knowledge"
private let INDEX = "/Users/FAKE/SlackMe/knowledge/work-app/INDEX.md"
private let CWD = "/Users/FAKE/work/app/src"

/// The exact stdout for a session in ~/work/app with the folder at `hub`: one object, no newline.
private func want(hub: String = HUB) -> String {
  #"{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":""# + HubText.sessionStart(root: hub, label: "work-app") + #""}}"#
}

private struct StartRig {
  let root: TempDataRoot
  /// nil leaves the block out of the config.
  init(hub: JSONValue? = ["enabled": true, "dir": "~/SlackMe/knowledge"], projects: JSONValue? = ["~/work/app"]) throws {
    root = try TempDataRoot()
    var cfg = JSObject()
    if let hub { cfg["hub"] = hub }
    if let projects { cfg["knowledge"] = ["chatDecisions": ["projects": projects]] }
    try writeConfig(JSONWriter.stringify(.object(cfg)))
  }
  func writeConfig(_ text: String) throws { try FS.writeFile(root.paths.configFile, text) }
  func remove() { root.remove() }
  /// The config loads: a silent case is silent for its own reason, not because the rig's config was refused.
  var loads: Bool { (try? ConfigLoader.load(file: root.paths.configFile)) != nil }

  /// A SessionStart event as Claude Code sends it (FAKE values).
  static func event(cwd: String = CWD, source: String = "startup", name: String = "SessionStart") -> JSONValue {
    .object(JSObject([
      ("session_id", "5e55f00d-FAKE"), ("transcript_path", "/Users/FAKE/.claude/projects/p/s.jsonl"), ("cwd", .string(cwd)),
      ("hook_event_name", .string(name)), ("source", .string(source)), ("model", "FAKE-model"), ("permission_mode", "default"),
    ]))
  }

  /// In-process, FAKE paths: only `index` exists; `link` (if any) resolves elsewhere.
  func out(_ stdin: String, index: String = INDEX, link: String? = nil) -> String {
    SessionStart.output(
      stdin: Array(stdin.utf8), paths: root.paths, home: HOME, currentDirectory: "/", realPath: { $0 == link ? "/Users/FAKE/elsewhere" : $0 },
      isFile: { $0 == index })
  }
  func out(_ event: JSONValue = StartRig.event(), index: String = INDEX, link: String? = nil) -> String {
    out(JSONWriter.stringify(event), index: index, link: link)
  }
}

private func names(_ dir: String) -> [String] { ((try? FS.readdir(dir)) ?? []).sorted() }

@Suite("session-start")
struct SessionStartTests {
  @Test("a session in a work project, the folder on and its INDEX.md there: exactly one JSON object, no newline; every source")
  func pointer() throws {
    let r = try StartRig()
    defer { r.remove() }
    let o = r.out()
    #expect(o == want())
    let parsed = try JSONParser.parse(o)
    #expect(parsed.objectValue?.keys == ["hookSpecificOutput"] && parsed["hookSpecificOutput"]?.objectValue?.keys == ["hookEventName", "additionalContext"])
    let text = HubText.sessionStart(root: HUB, label: "work-app")
    #expect(parsed["hookSpecificOutput"]?["additionalContext"]?.stringValue == text && text.contains(INDEX) && text.contains("\(HUB)/INDEX.md"))
    #expect(jsLength(o) < 10_000, "Claude Code caps context at 10,000 characters")
    for source in ["startup", "resume", "clear", "compact", "fork"] { #expect(r.out(StartRig.event(source: source)) == want(), "\(source)") }
    #expect(r.out(StartRig.event(cwd: "/Users/FAKE/work/app")) == want(), "the project root itself")
  }

  @Test("an absolute folder and a cloud-synced one (a warning, still usable) point the same way")
  func locations() throws {
    let abs = try StartRig(hub: ["enabled": true, "dir": .string(HUB)])
    defer { abs.remove() }
    #expect(abs.out() == want())
    let cloud = "/Users/FAKE/Library/CloudStorage/FAKE/knowledge"
    let c = try StartRig(hub: ["enabled": true, "dir": "~/Library/CloudStorage/FAKE/knowledge"])
    defer { c.remove() }
    #expect(c.out(index: "\(cloud)/work-app/INDEX.md") == want(hub: cloud))
  }

  @Test("the folder off, or never configured: nothing")
  func hubOff() throws {
    let off = try StartRig(hub: ["enabled": false, "dir": "~/SlackMe/knowledge"])
    defer { off.remove() }
    #expect(off.loads && off.out() == "")
    let none = try StartRig(hub: nil)
    defer { none.remove() }
    #expect(none.loads && none.out() == "", "hub.enabled defaults to off")
  }

  @Test("a location HubLayout.check refuses: nothing, even with an INDEX.md there")
  func refused() throws {
    let cases: [(dir: String, index: String, link: String?)] = [
      ("knowledge", INDEX, nil),  // relative
      ("/tmp/knowledge", "/tmp/knowledge/work-app/INDEX.md", nil),  // a system folder
      ("~/work/app/knowledge", "/Users/FAKE/work/app/knowledge/work-app/INDEX.md", nil),  // inside a work project (a git repo)
      ("/Users/FAKE", "/Users/FAKE/work-app/INDEX.md", nil),  // the home folder
      ("~/.claude/knowledge", "/Users/FAKE/.claude/knowledge/work-app/INDEX.md", nil),
      ("~/Slack Me/knowledge", "/Users/FAKE/Slack Me/knowledge/work-app/INDEX.md", nil),  // a space breaks the read rule
      ("~/SlackMe/knowledge", INDEX, HUB),  // resolves elsewhere through a symlink
    ]
    for c in cases {
      let r = try StartRig(hub: ["enabled": true, "dir": .string(c.dir)])
      defer { r.remove() }
      #expect(r.loads && r.out(index: c.index, link: c.link) == "", "\(c.dir)")
    }
  }

  @Test("a session outside the work projects (or none configured): nothing")
  func outside() throws {
    let r = try StartRig()
    defer { r.remove() }
    #expect(r.out() == want(), "the same rig prints for a session in the project")
    #expect(r.out(StartRig.event(cwd: "/Users/FAKE/side/project")) == "")
    #expect(r.out(StartRig.event(cwd: "/Users/FAKE/work/app-2")) == "", "a prefix is not a parent")
    #expect(r.out(StartRig.event(cwd: "/Users/FAKE/work")) == "", "above the project")
    let empty = try StartRig(projects: [])
    defer { empty.remove() }
    #expect(empty.loads && empty.out() == "")
    let unset = try StartRig(projects: nil)
    defer { unset.remove() }
    #expect(unset.loads && unset.out() == "")
  }

  @Test("a project root above HOME (label \"..\") never points outside the folder")
  func parentLabel() throws {
    let hub = "/nix/FAKE/knowledge"  // not a system folder, not under or above either root
    let r = try StartRig(hub: ["enabled": true, "dir": .string(hub)], projects: ["/Users/FAKE/home/work/app", "/Users/FAKE"])
    defer { r.remove() }
    let files: Set = ["\(hub)/work-app/INDEX.md", "/nix/FAKE/INDEX.md"]
    func out(_ cwd: String) -> String {
      SessionStart.output(
        stdin: Array(JSONWriter.stringify(StartRig.event(cwd: cwd)).utf8), paths: r.root.paths, home: "/Users/FAKE/home", currentDirectory: "/",
        realPath: { $0 }, isFile: { files.contains($0) })
    }
    #expect(out("/Users/FAKE/home/work/app/src") == want(hub: hub), "a project under HOME points")
    #expect(out("/Users/FAKE/work") == "", "\"..\" would be the folder's parent")
  }

  @Test("no INDEX.md for this project (yet): nothing")
  func noIndex() throws {
    let r = try StartRig()
    defer { r.remove() }
    #expect(r.out() == want(), "the same rig prints with the project's INDEX.md")
    #expect(r.out(index: "") == "", "no file at all")
    #expect(r.out(index: "\(HUB)/INDEX.md") == "", "only the folder's own map")
    #expect(r.out(index: "\(HUB)/other/INDEX.md") == "", "another project's")
  }

  @Test("bad stdin: garbage, not an object, no cwd, another event, over the cap: nothing")
  func badStdin() throws {
    let r = try StartRig()
    defer { r.remove() }
    #expect(r.out() == want(), "the same rig prints for a good event")
    func ev(_ pairs: [(String, JSONValue)]) -> String { JSONWriter.stringify(.object(JSObject(pairs))) }
    let bad = [
      "", "garbage", "null", "[]", "5", "{}", #"{"cwd":"#, ev([("cwd", .string(CWD))]), ev([("hook_event_name", "SessionStart")]),
      ev([("hook_event_name", "SessionStart"), ("cwd", "")]), ev([("hook_event_name", "SessionStart"), ("cwd", 5)]),
      ev([("hook_event_name", 5), ("cwd", .string(CWD))]),
    ]
    for stdin in bad { #expect(r.out(stdin) == "", "\(stdin)") }
    for name in ["SessionEnd", "PreCompact", "UserPromptSubmit", "sessionstart"] { #expect(r.out(StartRig.event(name: name)) == "", "\(name)") }
    var big = try #require(StartRig.event().objectValue)
    big["session_title"] = .string(String(repeating: "x", count: SessionStart.maxEventBytes))
    #expect(r.out(.object(big)) == "", "over the cap")
    big["session_title"] = .string(String(repeating: "x", count: 4096))
    #expect(r.out(.object(big)) == want(), "a long event under the cap still works")
  }

  @Test("a config it cannot read (missing, not JSON, refused by the schema, unreadable): nothing — it fails closed")
  func badConfig() throws {
    let r = try StartRig()
    defer { r.remove() }
    #expect(r.out() == want())
    let good = try FS.readText(r.root.paths.configFile)
    let bad = [
      "{not json", "",
      #"{"hub":{"enabled":"yes","dir":"~/SlackMe/knowledge"},"knowledge":{"chatDecisions":{"projects":["~/work/app"]}}}"#,
      #"{"hub":{"enabled":true,"dir":"~/SlackMe/knowledge","FAKE":1},"knowledge":{"chatDecisions":{"projects":["~/work/app"]}}}"#,
      #"{"hub":{"enabled":true,"dir":"~/SlackMe/knowledge"},"knowledge":{"chatDecisions":{"projects":"not an array"}}}"#,
    ]
    for text in bad {
      try r.writeConfig(text)
      #expect(r.out() == "", "\(text)")
    }
    try r.writeConfig(good)
    #expect(r.out() == want())
    chmod(r.root.paths.configFile, 0o000)
    #expect(r.out() == "", "unreadable")
    chmod(r.root.paths.configFile, 0o600)
    FS.rm(r.root.paths.configFile)
    #expect(r.out() == "", "missing")
  }

  @Test("the real binary without a usable folder: exit 0, nothing on stdout or stderr, nothing written")
  func binarySilent() async throws {
    let bin = try #require(GuardTest.binary, "slackme-guard must be built next to the tests")
    let home = try TempDataRoot.makeTempDir("slackme-home-")
    defer { FS.rm(home, recursive: true) }
    // INDEX.md is there, but the folder is a temp dir: a system folder to HubLayout.check.
    let hub = JSPath.join(home, "knowledge")
    try FS.mkdirp(JSPath.join(hub, "work-app"))
    try FS.writeFile(JSPath.join(hub, "work-app", "INDEX.md"), "# FAKE\n")
    let r = try StartRig(hub: ["enabled": true, "dir": .string(hub)])
    defer { r.remove() }
    let data = r.root.paths.dataRoot
    let before = (names(data), names(home))
    let event = JSONWriter.stringify(StartRig.event(cwd: JSPath.join(home, "work", "app", "src")))
    let env = ["PATH": "/usr/bin:/bin", "HOME": home]
    let cmd = HookCommand.command(.sessionStart, binary: bin, dataRoot: data)
    func silent(_ what: String, _ command: String = cmd, stdin: String = event) async throws {
      let o = try await GuardTest.sh(command, stdin: stdin, env: env)
      #expect(o.code == 0 && o.stdout.isEmpty && o.stderr.isEmpty, "\(what): \(o.code) \(o.stdout) \(o.stderr)")
    }
    try await silent("refused location")
    try await silent("the installed form", cmd + " || true")
    for stdin in ["", "garbage", "null", "{}"] { try await silent("stdin \(stdin)", stdin: stdin) }
    try await silent("no data root", HookCommand.command(.sessionStart, binary: bin, dataRoot: "/nonexistent/data"))
    try r.writeConfig("{not json")
    try await silent("bad config")
    FS.rm(r.root.paths.configFile)
    try await silent("no config")
    #expect(names(data) == before.0 && !FS.exists(JSPath.join(data, "state")), "nothing written in the data root")
    #expect(names(home) == before.1, "nothing written in HOME")
  }

  @Test("the real binary prints the pointer where a usable folder exists, byte for byte; an INDEX.md that is a folder prints nothing")
  func binaryPointer() async throws {
    let bin = try #require(GuardTest.binary, "slackme-guard must be built next to the tests")
    let products = try #require(realpath(TestProducts.dir, nil).map { p in
      defer { free(p) }
      return String(cString: p)
    })
    var template = Array(JSPath.join(products, "slackme-hub-XXXXXX").utf8CString)
    let made = try #require(mkdtemp(&template).map { String(cString: $0) })
    defer { FS.rm(made, recursive: true) }
    let home = try TempDataRoot.makeTempDir("slackme-home-")
    defer { FS.rm(home, recursive: true) }
    let r = try StartRig(hub: ["enabled": true, "dir": .string(made)])
    defer { r.remove() }
    var hub = Config.Hub()
    hub.enabled = true
    hub.dir = made
    // A build dir under a system folder (a --scratch-path in /tmp) cannot hold a usable folder: nothing to show here.
    guard HubLayout.check(hub, home: home, dataRoot: r.root.paths.dataRoot, projectRoots: ["~/work/app"]).usable else { return }
    let index = JSPath.join(made, "work-app", "INDEX.md")
    try FS.mkdirp(JSPath.dirname(index))
    try FS.writeFile(index, "# FAKE\n")
    let event = JSONWriter.stringify(StartRig.event(cwd: JSPath.join(home, "work", "app", "src")))
    let env = ["PATH": "/usr/bin:/bin", "HOME": home]
    let cmd = HookCommand.command(.sessionStart, binary: bin, dataRoot: r.root.paths.dataRoot)
    for command in [cmd, cmd + " || true"] {
      let o = try await GuardTest.sh(command, stdin: event, env: env)
      #expect(o.code == 0 && o.stdout == want(hub: made) && o.stderr.isEmpty, "\(command): \(o.code) \(o.stdout) \(o.stderr)")
    }
    FS.rm(index)
    try FS.mkdirp(index)
    let dir = try await GuardTest.sh(cmd, stdin: event, env: env)
    #expect(dir.code == 0 && dir.stdout.isEmpty && dir.stderr.isEmpty)
  }
}
