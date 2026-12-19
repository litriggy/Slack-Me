// Tool packages (SlackMeKit ToolManifest/ToolLayout, SlackMePack ToolFiles/ToolCommand): the manifest's rules, folder and
// zip packages (links, names, quarantine, signatures), probe over the stub MCP server of slackme-test-stub, install and
// remove on a scratch data root, list's statuses, app-save's `secret` op for tool keys, LocalPack's readiness for an
// installed package, and the built `slackme-bot tool`. Scratch folders and invented values only; token-shaped values
// are built at run time.
import Darwin
import Foundation
@testable import SlackMePack
import SlackMeTesting
import Testing

/// One scratch world: a data root, a HOME, a folder for package sources and an inbox for zips.
struct ToolWorld {
  static let stub = TestProducts.executable("slackme-test-stub")

  let base: String
  let home: String
  let paths: Paths
  let src: String
  let inbox: String
  let log: String

  init(paths: Paths? = nil, home: String? = nil) throws {
    base = try TempDataRoot.makeTempDir("slackme-tool-")
    self.home = home ?? JSPath.join(base, "home")
    self.paths = paths ?? Paths(codeRoot: TestRepo.root, dataRoot: JSPath.join(base, "data"))
    src = JSPath.join(base, "src")
    inbox = JSPath.join(base, "inbox")
    log = JSPath.join(base, "mcp-log.jsonl")
    for d in [self.home, self.paths.dataRoot, src] { try FS.mkdirp(d) }
  }

  func remove() { FS.rm(base, recursive: true) }

  func env(_ extra: [String: String] = [:]) -> BotEnv {
    var v = ["HOME": home, "PATH": "/usr/bin:/bin"]
    for (k, x) in extra { v[k] = x }
    return BotEnv.load(paths: paths, base: v)
  }

  func ctx(arm64Host: Bool = true, env extra: [String: String] = [:]) -> ToolContext {
    ToolContext(paths: paths, env: env(extra), home: home, cwd: base, inbox: inbox, arm64Host: arm64Host, listTimeout: .seconds(20), log: { _ in })
  }

  /// The stub server's script (its log is this world's).
  func script(_ tools: [JSONValue], extra: JSObject = [:], name: String = "mcp") throws -> String {
    var o = extra
    o["tools"] = .array(tools)
    o["log"] = .string(log)
    let f = JSPath.join(base, "\(name).json")
    try FS.writeFile(f, JSONWriter.stringify(.object(o)))
    return f
  }

  /// Every message the stub servers received ({msg, env, pid}).
  var received: [JSONValue] {
    ((try? FS.readText(log)) ?? "").split(separator: "\n").compactMap { try? JSONParser.parse(String($0)) }
  }

  /// A package folder <src>/<folder>: the manifest (`fields` over the default one, a nil value removing the key), the
  /// stub as its command (a signed Mach-O) unless `script` gives a #! script instead, guide.md and icon.png.
  @discardableResult
  func package(_ fields: [String: JSONValue?] = [:], folder: String = "fake-notes.slackmetool", script: String? = nil, guide: Bool = true, icon: Bool = true) throws
    -> String
  {
    let stub = try #require(Self.stub, "slackme-test-stub is not built (swift build first)")
    var m = defaultManifest
    for (k, v) in fields { m[k] = v }
    let root = JSPath.join(src, folder)
    FS.rm(root, recursive: true)
    try FS.mkdirp(JSPath.join(root, "bin"))
    try FS.writeFile(JSPath.join(root, ToolLayout.manifestName), JSONWriter.stringify(.object(m), indent: 2))
    let command = JSPath.join(root, m["command"]?.stringValue ?? "bin/fake-notes-mcp")
    try FS.mkdirp(JSPath.dirname(command))
    if let script {
      try FS.writeFile(command, script, mode: 0o755)
    } else {
      try FileManager.default.copyItem(atPath: stub, toPath: command)
    }
    if guide { try FS.writeFile(JSPath.join(root, "guide.md"), "# Fake Notes\n\nnotes_search로 찾아요.\n") }
    if icon { try FS.writeFile(JSPath.join(root, "icon.png"), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0]) }
    return root
  }

  var defaultManifest: JSObject {
    [
      "format": 1, "id": "fake-notes", "name": "Fake Notes", "description": "Reads invented notes.", "version": "1.0.0", "command": "bin/fake-notes-mcp",
      "args": ["mcp", "{{script}}"], "env": ["FAKE_NOTES_MODE": "read", "FAKE_NOTES_STATE": "{{stateDir}}"],
      "settings": [["key": "script", "label": "스크립트", "help": "stub script", "required": true]],
      "tools": ["read": ["notes_search", "notes_get"]], "guide": "guide.md",
    ]
  }

  /// An approval-only package with a key file and a token: fake-tx.slackmetool.
  @discardableResult
  func txPackage(version: String = "1.0.0") throws -> String {
    try package(
      [
        "id": "fake-tx", "name": "Fake TX", "description": "Sends invented transfers.", "version": JSONValue.string(version), "command": "bin/fake-tx-mcp",
        "args": ["mcp", "{{script}}"], "env": ["FAKE_TX_NETWORK": "fakenet"],
        "secrets": [
          ["env": "FAKE_TX_KEY_FILE", "label": "서명 키 파일", "kind": "file", "required": true],
          ["env": "FAKE_TX_CREDENTIAL", "label": "API 자격 증명", "kind": "value", "required": true],
          ["env": "FAKE_TX_NOTE", "label": "메모", "kind": "value"],
        ],
        "tools": ["approval": ["send_tx"], "preflight": ["send_tx": "simulate_tx"]], "guide": nil,
      ], folder: "fake-tx.slackmetool", guide: false)
  }

  var notesTools: [JSONValue] {
    [
      ["name": "notes_search", "description": "Search the invented notes", "inputSchema": ["type": "object", "properties": ["q": ["type": "string"]]]],
      ["name": "notes_get", "inputSchema": ["type": "object"]],
    ]
  }

  var txTools: [JSONValue] {
    [["name": "send_tx", "inputSchema": ["type": "object", "properties": ["to": ["type": "string"]]]], ["name": "simulate_tx", "inputSchema": ["type": "object"]]]
  }

  func run(_ o: ToolCommand.Options, arm64Host: Bool = true, env: [String: String] = [:]) async -> JSONValue {
    await ToolCommand.run(o, ctx(arm64Host: arm64Host, env: env))
  }

  func inspect(_ path: String, arm64Host: Bool = true) async -> JSONValue { await run(ToolCommand.Options(sub: .inspect, target: path), arm64Host: arm64Host) }

  func install(_ path: String, sets: [String: String] = [:], read: [String]? = nil, approval: [String]? = nil, trust: Bool = false) async -> JSONValue {
    await run(ToolCommand.Options(sub: .install, target: path, sets: sets.map { ToolSettingInput(key: $0.key, value: $0.value) }, read: read, approval: approval, trust: trust))
  }

  func probe(_ path: String, sets: [String: String] = [:], trust: Bool = false, env: [String: String] = [:]) async -> JSONValue {
    await run(ToolCommand.Options(sub: .probe, target: path, sets: sets.map { ToolSettingInput(key: $0.key, value: $0.value) }, trust: trust), env: env)
  }

  func list() async -> [JSONValue] { (await run(ToolCommand.Options(sub: .list)))["tools"]?.arrayValue ?? [] }

  /// `xattr -w com.apple.quarantine …` (recursive for a folder), as a browser leaves it.
  func quarantine(_ path: String) async throws {
    let value = "0081;\(String(Int(Date().timeIntervalSince1970), radix: 16));FakeBrowser;"
    let r = try await ProcessRunner.run(ProcessSpec("/usr/bin/xattr", ["-w", "-r", ToolFiles.quarantineName, value, path], environment: ["PATH": "/usr/bin:/bin"], registry: nil))
    #expect(r.exitCode == 0, "\(r.stderrText)")
  }

  /// `ditto -c -k --keepParent <folder> <zip>`, as Finder's Compress does.
  func zip(_ folder: String, _ zip: String) async throws {
    let r = try await ProcessRunner.run(ProcessSpec(
      "/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--keepParent", folder, zip], environment: ["PATH": "/usr/bin:/bin"], registry: nil))
    #expect(r.exitCode == 0, "\(r.stderrText)")
  }
}

/// A zip of stored entries written by hand (CRCs left 0): only for zips refused before anything is unpacked.
func handZip(_ entries: [(name: String, mode: UInt32, flags: UInt16)]) -> [UInt8] {
  var out: [UInt8] = []
  var cd: [UInt8] = []
  func u16(_ v: Int, _ a: inout [UInt8]) { a += [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
  func u32(_ v: UInt32, _ a: inout [UInt8]) { a += [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)] }
  for e in entries {
    let offset = UInt32(out.count)
    let name = Array(e.name.utf8)
    let data: [UInt8] = jsEndsWith(e.name, "/") ? [] : Array("x".utf8)
    u32(0x0403_4B50, &out); u16(20, &out); u16(Int(e.flags), &out); u16(0, &out); u16(0, &out); u16(0, &out)
    u32(0, &out); u32(UInt32(data.count), &out); u32(UInt32(data.count), &out); u16(name.count, &out); u16(0, &out)
    out += name + data
    u32(0x0201_4B50, &cd); u16(0x031E, &cd); u16(20, &cd); u16(Int(e.flags), &cd); u16(0, &cd); u16(0, &cd); u16(0, &cd)
    u32(0, &cd); u32(UInt32(data.count), &cd); u32(UInt32(data.count), &cd); u16(name.count, &cd); u16(0, &cd); u16(0, &cd)
    u16(0, &cd); u16(0, &cd); u32(e.mode << 16, &cd); u32(offset, &cd)
    cd += name
  }
  let cdOffset = UInt32(out.count)
  out += cd
  u32(0x0605_4B50, &out); u16(0, &out); u16(0, &out); u16(entries.count, &out); u16(entries.count, &out)
  u32(UInt32(cd.count), &out); u32(cdOffset, &out); u16(0, &out)
  return out
}

private func strings(_ v: JSONValue?) -> [String] { (v?.arrayValue ?? []).compactMap(\.stringValue) }
private func problems(_ v: JSONValue) -> [String] { strings(v["problems"]) }

/// Built at run time, so no secret scanner mistakes this file for a leak.
private let fakeSlackToken = ["xoxb", "0000000000", "FAKEFAKEFAKE"].joined(separator: "-")

// MARK: - the manifest

@Suite("tool packages: the manifest (format 1)")
struct ToolManifestTests {
  static let valid: JSObject = [
    "format": 1, "id": "fake-notes", "name": "Fake Notes", "description": "Reads invented notes.", "version": "1.0.0", "command": "bin/fake-notes-mcp",
    "args": ["--repo", "{{repos}}", "--project={{project}}", "--state", "{{stateDir}}"], "env": ["FAKE_MODE": "read", "FAKE_PROJECTS": "{{repos}}"],
    "settings": [
      ["key": "project", "label": "프로젝트", "placeholder": "demo", "required": true],
      ["key": "repos", "label": "레포", "help": "하나 이상", "multiple": true],
    ],
    "tools": ["read": ["notes_search", "notes_get"]], "guide": "guide.md",
  ]

  static func parsed(_ change: (inout JSObject) -> Void) -> [String] {
    var o = valid
    change(&o)
    return ToolManifest.parse(.object(o)).problems
  }

  @Test("a valid manifest has no problem; settings and secrets get their defaults")
  func valid() {
    let (m, p) = ToolManifest.parse(.object(Self.valid))
    #expect(p.isEmpty, "\(p)")
    #expect(m.id == "fake-notes" && m.format == 1 && m.read == ["notes_search", "notes_get"] && m.approval.isEmpty && m.guide == "guide.md")
    #expect(m.settings == [
      ToolSetting(key: "project", label: "프로젝트", placeholder: "demo", required: true),
      ToolSetting(key: "repos", label: "레포", help: "하나 이상", multiple: true),
    ])
    #expect(m.env.map(\.key) == ["FAKE_MODE", "FAKE_PROJECTS"])
    var o = Self.valid
    o["tools"] = ["approval": ["send_tx"], "preflight": ["send_tx": "simulate_tx"]]
    o["secrets"] = [["env": "FAKE_TX_KEY_FILE", "label": "키 파일", "kind": "file", "required": true], ["env": "FAKE_TX_TOKEN", "label": "토큰", "kind": "value"]]
    let approvalOnly = ToolManifest.parse(.object(o))
    #expect(approvalOnly.problems.isEmpty, "\(approvalOnly.problems)")
    #expect(approvalOnly.manifest.secrets == [
      ToolSecret(env: "FAKE_TX_KEY_FILE", label: "키 파일", kind: .file, required: true), ToolSecret(env: "FAKE_TX_TOKEN", label: "토큰", kind: .value),
    ])
    #expect(approvalOnly.manifest.preflight.map { "\($0.tool)>\($0.check)" } == ["send_tx>simulate_tx"])
  }

  @Test("every rule: each broken manifest names the field it breaks (Korean)")
  func rules() {
    let token = fakeSlackToken
    let cases: [(String, (inout JSObject) -> Void, String)] = [
      ("format 2", { $0["format"] = 2 }, "format: 1이어야"),
      ("format missing", { $0["format"] = nil }, "format: 꼭 필요해요"),
      ("id shape", { $0["id"] = "Fake_Notes" }, "id: 소문자·숫자·-로"),
      ("id rex", { $0["id"] = "rex" }, "id: rex는 내장 Rex 서버의 id"),
      ("id not a string", { $0["id"] = 7 }, "id: 문자열이어야"),
      ("name empty", { $0["name"] = "" }, "name: 비어 있지 않은 한 줄"),
      ("name two lines", { $0["name"] = "a\nb" }, "name:"),
      ("description too long", { $0["description"] = .string(String(repeating: "x", count: 501)) }, "description:"),
      ("version shape", { $0["version"] = "1 0" }, "version:"),
      ("command outside bin", { $0["command"] = "fake-notes-mcp" }, "command: 패키지의 bin/ 아래"),
      ("command climbs out", { $0["command"] = "bin/../../x" }, "command:"),
      ("command absolute", { $0["command"] = "/usr/bin/true" }, "command:"),
      ("an unknown key", { $0["setting"] = [] }, "setting: 알 수 없는 항목이에요"),
      ("args not strings", { $0["args"] = ["a", 1] }, "args[1]: 문자열이어야"),
      ("args name an unknown setting", { $0["args"] = ["--x", "{{nope}}"] }, "args[1]: {{nope}}는 settings에 없는 이름"),
      ("args with two multiple settings", { o in
        o["settings"] = [["key": "a", "label": "A", "multiple": true], ["key": "b", "label": "B", "multiple": true]]
        o["args"] = ["{{a}}={{b}}"]
        o["env"] = [:]
      }, "args[0]: 여러 값 설정(multiple)은 한 인자에 하나만"),
      ("args with a line break", { $0["args"] = ["a\nb"] }, "args[0]: 한 줄"),
      ("args with a token", { $0["args"] = [.string(token)] }, "args[0]: 비밀값처럼"),
      ("env HOME", { $0["env"] = ["HOME": "/tmp"] }, "env.HOME: 쓸 수 없는 이름"),
      ("env SLACK_", { $0["env"] = ["SLACK_USER_TOKEN": "x"] }, "env.SLACK_USER_TOKEN: 쓸 수 없는 이름"),
      ("env not a name", { $0["env"] = ["1BAD": "x"] }, "env.1BAD: 환경변수 이름이 아니에요"),
      ("env with a token", { $0["env"] = ["FAKE_X": .string(token)] }, "env.FAKE_X: 비밀값처럼"),
      ("settings key stateDir", { $0["settings"] = [["key": "stateDir", "label": "x"]] }, "settings[0].key: stateDir는"),
      ("settings key twice", { o in
        o["settings"] = [["key": "project", "label": "a"], ["key": "project", "label": "b"], ["key": "repos", "label": "c", "multiple": true]]
      }, "settings[1].key: project가 두 번"),
      ("settings required not a bool", { $0["settings"] = [["key": "project", "label": "a", "required": "yes"], ["key": "repos", "label": "r"]] }, "settings[0].required: true나 false"),
      ("settings unknown key", { $0["settings"] = [["key": "project", "label": "a", "default": "x"], ["key": "repos", "label": "r"]] }, "settings[0].default: 알 수 없는 항목"),
      ("secrets with read tools", { $0["secrets"] = [["env": "FAKE_KEY_FILE", "label": "키", "kind": "file"]] }, "secrets: 읽기 도구(tools.read)가 있는 패키지는"),
      ("secret env lower-case", { o in
        o["tools"] = ["approval": ["send"]]
        o["secrets"] = [["env": "fake_key", "label": "키", "kind": "file"]]
      }, "secrets[0].env: 대문자로 시작하는"),
      ("secret env APPROVER_", { o in
        o["tools"] = ["approval": ["send"]]
        o["secrets"] = [["env": "APPROVER_USER_ID", "label": "키", "kind": "value"]]
      }, "secrets[0].env: 쓸 수 없는 이름"),
      ("secret env PATH", { o in
        o["tools"] = ["approval": ["send"]]
        o["secrets"] = [["env": "PATH", "label": "키", "kind": "value"]]
      }, "secrets[0].env: 쓸 수 없는 이름"),
      ("secret also in env", { o in
        o["tools"] = ["approval": ["send"]]
        o["secrets"] = [["env": "FAKE_MODE", "label": "키", "kind": "value"]]
      }, "secrets[0].env: FAKE_MODE는 env에도"),
      ("secret kind", { o in
        o["tools"] = ["approval": ["send"]]
        o["secrets"] = [["env": "FAKE_KEY", "label": "키", "kind": "token"]]
      }, "secrets[0].kind: file이나 value"),
      ("read and approval share a tool", { $0["tools"] = ["read": ["notes_get"], "approval": ["notes_get"]] }, "tools.approval[0]: notes_get는 read에도"),
      ("no tools", { $0["tools"] = ["read": []] }, "tools: 도구가 하나는"),
      ("tools missing", { $0["tools"] = nil }, "tools: 꼭 필요해요"),
      ("a tool name", { $0["tools"] = ["read": ["notes search"]] }, "tools.read[0]: 도구 이름이 아니에요"),
      ("preflight of a read tool", { $0["tools"] = ["read": ["notes_get"], "preflight": ["notes_get": "notes_search"]] }, "tools.preflight.notes_get: approval에 없는"),
      ("preflight is an approval tool", { $0["tools"] = ["approval": ["a", "b"], "preflight": ["a": "b"]] }, "tools.preflight.a: b는 승인 후 실행 도구라"),
      ("guide outside", { $0["guide"] = "../guide.md" }, "guide: 패키지 안 .md 파일"),
      ("guide not markdown", { $0["guide"] = "guide.txt" }, "guide:"),
    ]
    for (name, change, expected) in cases {
      let p = Self.parsed(change)
      #expect(p.contains { $0.hasPrefix(expected) }, "\(name): \(p)")
    }
    #expect(ToolManifest.parse([]).problems == ["slackme-tool.json: JSON 객체여야 해요"])
  }

  @Test("the owner's values: known settings, one value unless multiple, one line, no token, required ones given")
  func values() {
    let m = ToolManifest.parse(.object(Self.valid)).manifest
    func given(_ pairs: [(String, String)]) -> ([String: [String]], [String]) {
      let r = m.values(pairs.map { ToolSettingInput(key: $0.0, value: $0.1) })
      return (r.values, r.problems)
    }
    let ok = given([("project", " demo "), ("repos", "a"), ("repos", "b"), ("repos", " ")])
    #expect(ok.0 == ["project": ["demo"], "repos": ["a", "b"]] && ok.1.isEmpty, "\(ok)")
    #expect(given([]).1 == ["프로젝트 (project): 필요한 설정이에요"])
    #expect(given([("project", "a"), ("project", "b")]).1 == ["프로젝트 (project): 값을 하나만 받아요"])
    #expect(given([("project", "a"), ("nope", "x")]).1 == ["--set nope: 이 패키지에 없는 설정이에요"])
    #expect(given([("project", "a\nb")]).1.first?.hasPrefix("프로젝트 (project): 한 줄") == true)
    #expect(given([("project", fakeSlackToken)]).1.first?.hasPrefix("프로젝트 (project): 비밀값처럼 보여요") == true)
    #expect(given([("project", "pin-0000111122223333")]).1 == [], "an ordinary value")
    let known = m.values([ToolSettingInput(key: "project", value: "pin-0000111122223333")], secrets: ["pin-0000111122223333"])
    #expect(known.problems.first?.hasPrefix("프로젝트 (project): 비밀값처럼") == true, "a value the install knows as a secret")
    #expect(m.missing([:]) == ["project"] && m.missing(["project": ["x"]]).isEmpty)
  }

  @Test("render: {{key}} and {{stateDir}} filled; a multiple setting repeats its arg and joins with , in env; a setting without a value leaves out its arg, the bare flag before it, and its env var")
  func render() {
    let m = ToolManifest.parse(.object(Self.valid)).manifest
    let two = m.render(["project": ["demo"], "repos": ["org/a", "org/b"]], stateDir: "/Users/alex/data/state/tools/fake-notes")
    // "--repo" is an arg of its own: only "{{repos}}" repeats.
    #expect(two.args == ["--repo", "org/a", "org/b", "--project=demo", "--state", "/Users/alex/data/state/tools/fake-notes"], "\(two.args)")
    #expect(two.env.map { "\($0.key)=\($0.value)" } == ["FAKE_MODE=read", "FAKE_PROJECTS=org/a,org/b"])
    let none = m.render([:], stateDir: "/s")
    #expect(none.args == ["--state", "/s"], "no value: nothing dangles (no bare --repo, no --project=)")
    #expect(none.env.map { "\($0.key)=\($0.value)" } == ["FAKE_MODE=read"], "an env var whose setting has no value is left out")
    let some = m.render(["project": ["demo"]], stateDir: "/s")
    #expect(some.args == ["--project=demo", "--state", "/s"], "\(some.args)")
    var flagged = Self.valid
    flagged["args"] = ["--project", "{{project}}", "--verbose", "--repo", "{{repos}}", "--state", "{{stateDir}}"]
    let pairs = ToolManifest.parse(.object(flagged)).manifest.render(["project": ["demo"]], stateDir: "/s")
    #expect(pairs.args == ["--project", "demo", "--verbose", "--state", "/s"], "only the flag right before an empty setting goes: \(pairs.args)")
    var o = Self.valid
    o["args"] = ["--repo={{repos}}"]
    let each = ToolManifest.parse(.object(o)).manifest.render(["repos": ["a", "b"]], stateDir: "/s")
    #expect(each.args == ["--repo=a", "--repo=b"])
  }
}

// MARK: - everything that starts a process (codesign, ditto, xattr, the stub MCP server, the built bot): one at a time

@Suite("tool packages: processes", .serialized)
struct ToolProcessTests {}

extension ToolProcessTests {
  @Suite("folders, zips, links, quarantine and signatures")
  struct Files {
    @Test("inspect a folder: the manifest's fields, guide, icon, signed (the stub is an ad-hoc signed Mach-O), not quarantined, not installed; nothing runs")
    func inspectFolder() async throws {
      let w = try ToolWorld()
      defer { w.remove() }
      let root = try w.package()
      let r = await w.inspect(root)
      #expect(r["ok"] == true && problems(r).isEmpty, "\(r)")
      let p = try #require(r["package"])
      #expect(p["path"] == .string(ToolFiles.realPath(root) ?? root))
      #expect(p["id"] == "fake-notes" && p["format"] == 1 && p["version"] == "1.0.0" && p["command"] == "bin/fake-notes-mcp")
      #expect(p["args"] == ["mcp", "{{script}}"] && p["env"] == ["FAKE_NOTES_MODE": "read", "FAKE_NOTES_STATE": "{{stateDir}}"])
      #expect(p["settings"] == [["key": "script", "label": "스크립트", "help": "stub script", "placeholder": nil, "required": true, "multiple": false]])
      #expect(p["secrets"] == [] && p["tools"] == ["read": ["notes_search", "notes_get"], "approval": [], "preflight": [:]])
      #expect(p["guide"] == true && p["icon"] == true && p["quarantined"] == false && p["signed"] == true && p["installed"] == .null)
      #expect(w.received.isEmpty, "inspect starts nothing")
      let keys = p.objectValue?.keys ?? []
      #expect(keys == ["path", "format", "id", "name", "description", "version", "command", "args", "env", "settings", "secrets", "tools", "guide", "icon", "quarantined", "signed", "installed"])
    }

    @Test("not a package: a missing path, a plain folder, a text file, no manifest, a manifest that is no JSON object (ok:false, error = first problem)")
    func notPackages() async throws {
      let w = try ToolWorld()
      defer { w.remove() }
      let missing = await w.inspect(JSPath.join(w.base, "nope.slackmetool"))
      #expect(missing["ok"] == false && missing["error"]?.stringValue?.hasPrefix("파일이나 폴더가 없어요") == true, "\(missing)")
      let plain = JSPath.join(w.base, "plain")
      try FS.mkdirp(plain)
      #expect((await w.inspect(plain))["error"] == .string(ToolFiles.Text.notPackage))
      let text = JSPath.join(w.base, "notes.txt")
      try FS.writeFile(text, "hello")
      #expect((await w.inspect(text))["error"] == .string(ToolFiles.Text.notPackage))
      let empty = JSPath.join(w.base, "empty.slackmetool")
      try FS.mkdirp(empty)
      #expect((await w.inspect(empty))["error"] == .string(ToolFiles.Text.noManifest))
      let bad = try w.package()
      try FS.writeFile(JSPath.join(bad, ToolLayout.manifestName), "{ not json")
      let r = await w.inspect(bad)
      #expect(r == ["ok": false, "error": .string(ToolFiles.Text.manifestNotJSON), "problems": [.string(ToolFiles.Text.manifestNotJSON)]])
    }

    @Test("an invalid manifest still inspects (ok:true) with its problems; the folder must be named <id>.slackmetool")
    func problemsListed() async throws {
      let w = try ToolWorld()
      defer { w.remove() }
      let root = try w.package(["version": "one two"], folder: "other-name.slackmetool")
      let r = await w.inspect(root)
      #expect(r["ok"] == true)
      #expect(problems(r) == [
        "version: 1.2.0 같은 버전이어야 해요 (영문·숫자·. + _ -, 40자까지)",
        "폴더 이름이 other-name.slackmetool인데 id는 fake-notes예요 · fake-notes.slackmetool이어야 해요",
      ])
    }

    @Test("links are refused anywhere (a guide linked to a private file never reaches answer knowledge); a missing or non-executable command is named")
    func linksAndCommands() async throws {
      let w = try ToolWorld()
      defer { w.remove() }
      let secret = JSPath.join(w.home, "private.md")
      try FS.writeFile(secret, "private")
      let root = try w.package(guide: false)
      #expect(symlink(secret, JSPath.join(root, "guide.md")) == 0)
      #expect(symlink("fake-notes-mcp", JSPath.join(root, "bin", "alias")) == 0)
      let r = await w.inspect(root)
      #expect(problems(r) == [
        "패키지 안에 링크(symlink)가 있어요: bin/alias · 링크 없이 실제 파일로 담아 주세요",
        "패키지 안에 링크(symlink)가 있어요: guide.md · 링크 없이 실제 파일로 담아 주세요",
        "guide.md: 일반 파일이 아니에요",
      ], "\(r)")
      #expect(r["package"]?["guide"] == false)
      let noExec = try w.package()
      #expect(chmod(JSPath.join(noExec, "bin", "fake-notes-mcp"), 0o644) == 0)
      #expect(problems(await w.inspect(noExec)) == ["bin/fake-notes-mcp: 실행 권한이 없어요 (chmod +x)"])
      let gone = try w.package()
      FS.rm(JSPath.join(gone, "bin", "fake-notes-mcp"))
      #expect(problems(await w.inspect(gone)) == ["bin/fake-notes-mcp: 패키지에 없어요"])
      let notMachO = try w.package(script: "plain text, not a program\n")
      #expect(problems(await w.inspect(notMachO)) == ["bin/fake-notes-mcp: macOS 실행 파일(Mach-O)이나 #! 스크립트가 아니에요"])
      let badIcon = try w.package()
      try FS.writeFile(JSPath.join(badIcon, "icon.png"), "GIF89a")
      let icon = await w.inspect(badIcon)
      #expect(problems(icon) == ["icon.png: PNG 그림이 아니에요"] && icon["package"]?["icon"] == false)
    }

    @Test("signatures: a #! script runs unsigned (signed false, no problem); an unsigned arm64 Mach-O is named on an arm64 Mac only")
    func signatures() async throws {
      let w = try ToolWorld()
      defer { w.remove() }
      let script = try w.package(script: "#!/bin/sh\nexec /bin/cat\n")
      let s = await w.inspect(script)
      #expect(problems(s).isEmpty && s["package"]?["signed"] == false, "\(s)")
      let root = try w.package()
      let bin = JSPath.join(root, "bin", "fake-notes-mcp")
      let r = try await ProcessRunner.run(ProcessSpec("/usr/bin/codesign", ["--remove-signature", bin], environment: ["PATH": "/usr/bin:/bin"], registry: nil))
      #expect(r.exitCode == 0, "\(r.stderrText)")
      let unsigned = await w.inspect(root, arm64Host: true)
      #expect(unsigned["package"]?["signed"] == false)
      #if arch(arm64)
        #expect(problems(unsigned) == [
          "bin/fake-notes-mcp: 서명이 없는 arm64 실행 파일이라 이 맥에서 실행되지 않아요 · 만든 사람이 서명해야 해요 (ad-hoc 서명 codesign -s -도 괜찮아요)"
        ])
        #expect(problems(await w.inspect(root, arm64Host: false)).isEmpty, "an Intel Mac would run it")
        let install = await w.install(root, sets: ["script": "/dev/null"], read: ["notes_search"])
        #expect(install["ok"] == false && !FS.exists(ToolLayout.installDir(w.paths, id: "fake-notes")), "refused, nothing copied")
      #endif
    }

    @Test("a zip: one <id>.slackmetool folder, unpacked into the inbox (the same zip, the same place); the zip's quarantine reaches every file")
    func zips() async throws {
      let w = try ToolWorld()
      defer { w.remove() }
      let root = try w.package()
      let zip = JSPath.join(w.base, "fake-notes.zip")
      try await w.zip(root, zip)
      let r = await w.inspect(zip)
      #expect(r["ok"] == true && problems(r).isEmpty, "\(r)")
      let path = try #require(r["package"]?["path"]?.stringValue)
      #expect(jsStartsWith(path, w.inbox + "/") && jsEndsWith(path, "/fake-notes.slackmetool"), "\(path)")
      #expect(FileManager.default.isExecutableFile(atPath: JSPath.join(path, "bin", "fake-notes-mcp")) && FS.exists(JSPath.join(path, "guide.md")))
      #expect(r["package"]?["quarantined"] == false && r["package"]?["signed"] == true)
      let again = await w.inspect(zip)
      #expect(again["package"]?["path"] == .string(path), "the same folder again")
      let inFolder = await w.inspect(path)
      #expect(inFolder["ok"] == true && problems(inFolder).isEmpty, "the unpacked folder inspects as a folder")
      try await w.quarantine(zip)
      let q = await w.inspect(zip)
      #expect(q["package"]?["quarantined"] == true)
      let qPath = try #require(q["package"]?["path"]?.stringValue)
      #expect(ToolFiles.quarantine(JSPath.join(qPath, "bin", "fake-notes-mcp")) != nil, "the unpacked command carries the quarantine")
      #expect((await w.inspect(qPath))["package"]?["quarantined"] == true, "and so does the folder on its own")
    }

    @Test("zips refused before anything is unpacked: two folders, .. or absolute paths, a link, encryption, no .slackmetool folder; macOS junk is ignored")
    func badZips() async throws {
      let w = try ToolWorld()
      defer { w.remove() }
      let dir: UInt32 = 0o040755
      let file: UInt32 = 0o100644
      func check(_ name: String, _ entries: [(name: String, mode: UInt32, flags: UInt16)], _ expected: String) async throws {
        let zip = JSPath.join(w.base, "\(name).zip")
        try FS.writeFile(zip, handZip(entries))
        let r = await w.inspect(zip)
        #expect(r["ok"] == false && r["error"] == .string(expected), "\(name): \(r)")
      }
      let manifest: (name: String, mode: UInt32, flags: UInt16) = ("fake-notes.slackmetool/slackme-tool.json", file, 0)
      try await check("two", [("fake-notes.slackmetool/", dir, 0), manifest, ("other.slackmetool/x", file, 0)], ToolFiles.Text.zipOneFolder)
      try await check("dots", [manifest, ("fake-notes.slackmetool/../../escape", file, 0)], ToolFiles.Text.zipPath("fake-notes.slackmetool/../../escape"))
      try await check("absolute", [manifest, ("/tmp/escape", file, 0)], ToolFiles.Text.zipPath("/tmp/escape"))
      try await check("link", [manifest, ("fake-notes.slackmetool/bin/x", 0o120777, 0)], ToolFiles.Text.link("fake-notes.slackmetool/bin/x"))
      try await check("encrypted", [("fake-notes.slackmetool/slackme-tool.json", file, 1)], ToolFiles.Text.zipEncrypted)
      try await check("suffix", [("fake-notes/slackme-tool.json", file, 0)], ToolFiles.Text.zipOneFolder)
      try await check("flat", [("slackme-tool.json", file, 0)], ToolFiles.Text.zipOneFolder)
      #expect(!FS.exists(w.inbox) || ((try? FS.readdir(w.inbox)) ?? []).isEmpty, "nothing was unpacked")
      // Finder's own zips carry __MACOSX/ and .DS_Store: ignored.
      let junk = JSPath.join(w.base, "junk.zip")
      try FS.writeFile(junk, handZip([("__MACOSX/", dir, 0), ("__MACOSX/._x", file, 0), (".DS_Store", file, 0), manifest]))
      #expect(ToolFiles.zipTop(try #require(ToolFiles.zipEntries(junk)).entries) == .success("fake-notes.slackmetool"))
    }
  }
}

// MARK: - probe, install, remove, list

extension ToolProcessTests {
  @Suite("probe, install, remove and list on a scratch data root (stub MCP server)")
  struct Commands {
    @Test("probe: tools/list of the server started with the settings filled in, HOME/PATH/env only — never a secret, even one in .env")
    func probe() async throws {
      let w = try ToolWorld()
      defer { w.remove() }
      let root = try w.package()
      let script = try w.script(w.notesTools)
      try FS.writeFile(w.paths.envFile, "FAKE_TX_CREDENTIAL=fake-credential-never-0000\nOTHER_FAKE=never\n", mode: 0o600)
      let r = await w.probe(root, sets: ["script": script])
      #expect(r == [
        "ok": true,
        "tools": [
          ["name": "notes_search", "description": "Search the invented notes", "inputSchema": ["type": "object", "properties": ["q": ["type": "string"]]]],
          ["name": "notes_get", "description": nil, "inputSchema": ["type": "object"]],
        ],
        "problems": [],
      ], "\(r)")
      let env = try #require(w.received.first?["env"]?.objectValue)
      let state = ToolLayout.stateDir(w.paths, id: "fake-notes")
      #expect(env == JSObject([("FAKE_NOTES_MODE", "read"), ("FAKE_NOTES_STATE", .string(state)), ("HOME", .string(w.home)), ("PATH", "/usr/bin:/bin")]), "\(env)")
      #expect(String(try FS.stat(state).mode & 0o777, radix: 8) == "700", "{{stateDir}} is made 0700")
      // A secret-holding package (approval tools only) is probed without its secrets too.
      let tx = try w.txPackage()
      let txScript = try w.script(w.txTools, name: "tx")
      let t = await w.probe(tx, sets: ["script": txScript])
      #expect(t["ok"] == true, "\(t)")
      let txEnv = try #require(w.received.last?["env"]?.objectValue)
      #expect(txEnv.keys == ["FAKE_TX_NETWORK", "HOME", "PATH"], "\(txEnv)")
    }

    @Test("probe: declared tools the server does not list are a problem (still ok); a bad package, a missing setting or a failing server is ok:false")
    func probeProblems() async throws {
      let w = try ToolWorld()
      defer { w.remove() }
      let root = try w.package()
      let partial = await w.probe(root, sets: ["script": try w.script([w.notesTools[0]])])
      #expect(partial["ok"] == true && problems(partial) == ["선언한 도구가 서버의 도구 목록에 없어요: notes_get"])
      #expect(await w.probe(root) == ["ok": false, "error": "스크립트 (script): 필요한 설정이에요", "problems": ["스크립트 (script): 필요한 설정이에요"]])
      let crash = await w.probe(root, sets: ["script": try w.script([], extra: ["exitOnInitialize": true], name: "crash")])
      #expect(crash["ok"] == false && crash["error"]?.stringValue?.hasPrefix("fake-notes 서버와 연결하지 못했어요") == true, "\(crash)")
      let bad = try w.package(["version": "x y"])
      let b = await w.probe(bad, sets: ["script": try w.script(w.notesTools)])
      #expect(b["ok"] == false && problems(b).first?.hasPrefix("version:") == true)
    }

    @Test("quarantine: probe and install refuse it without --trust and start nothing; --trust probes a scratch copy and installs a copy without it")
    func quarantine() async throws {
      let w = try ToolWorld()
      defer { w.remove() }
      let root = try w.package()
      let script = try w.script(w.notesTools)
      try await w.quarantine(root)
      let text = "인터넷에서 받은 패키지예요 (macOS 격리 표시) · 만든 사람을 믿을 수 있으면 신뢰한다고 확인해 주세요"
      #expect(await w.probe(root, sets: ["script": script]) == ["ok": false, "error": .string(text), "problems": [.string(text)]])
      #expect(await w.install(root, sets: ["script": script], read: ["notes_search"]) == ["ok": false, "error": .string(text), "problems": [.string(text)]])
      #expect(w.received.isEmpty && !FS.exists(ToolLayout.installDir(w.paths, id: "fake-notes")), "nothing ran, nothing was copied")
      let p = await w.probe(root, sets: ["script": script], trust: true)
      #expect(p["ok"] == true && (p["tools"]?.arrayValue?.count ?? 0) == 2, "a quarantined program would be killed: \(p)")
      #expect(ToolFiles.quarantine(JSPath.join(root, "bin", "fake-notes-mcp")) != nil, "the package itself keeps its quarantine")
      #expect(((try? FS.readdir(w.inbox)) ?? []).isEmpty, "the scratch copy is gone")
      let i = await w.install(root, sets: ["script": script], read: ["notes_search"], trust: true)
      #expect(i["ok"] == true, "\(i)")
      let dest = ToolLayout.installDir(w.paths, id: "fake-notes")
      #expect(ToolFiles.quarantine(dest) == nil && ToolFiles.quarantine(JSPath.join(dest, "bin", "fake-notes-mcp")) == nil)
      let server = try #require(i["server"])
      let tools = try await MCPClient.listTools(
        MCPLaunch(
          server: "fake-notes", command: try #require(server["command"]?.stringValue), args: strings(server["args"]),
          environment: ["HOME": w.home, "PATH": "/usr/bin:/bin"], timeout: .seconds(20)), log: { _ in })
      #expect(tools.map(\.name) == ["notes_search", "notes_get"], "the installed copy runs")
    }

    @Test("install: the copy, its record, guide and state folder, and the mcpServers entry (absolute command, filled args, no config written)")
    func install() async throws {
      let w = try ToolWorld()
      defer { w.remove() }
      let root = try w.package()
      let script = try w.script(w.notesTools)
      let r = await w.install(root, sets: ["script": script], read: ["notes_search", "notes_get"])
      let dest = ToolLayout.installDir(w.paths, id: "fake-notes")
      let state = ToolLayout.stateDir(w.paths, id: "fake-notes")
      #expect(r == [
        "ok": true, "id": "fake-notes",
        "server": [
          "command": .string(JSPath.join(dest, "bin/fake-notes-mcp")), "args": ["mcp", .string(script)],
          "env": ["FAKE_NOTES_MODE": "read", "FAKE_NOTES_STATE": .string(state)], "secretEnv": [], "tools": ["notes_search", "notes_get"],
          "approvalTools": [], "preflight": [:],
        ],
        "secrets": [],
      ], "\(r)")
      #expect(r.objectValue?.keys == ["ok", "id", "server", "secrets"])
      #expect(r["server"]?.objectValue?.keys == ["command", "args", "env", "secretEnv", "tools", "approvalTools", "preflight"])
      #expect(FileManager.default.isExecutableFile(atPath: JSPath.join(dest, "bin/fake-notes-mcp")) && FS.exists(JSPath.join(dest, "icon.png")))
      #expect(try FS.readText(ToolLayout.guideFile(w.paths, id: "fake-notes")) == "# Fake Notes\n\nnotes_search로 찾아요.\n")
      #expect(ToolLayout.guideFile(w.paths, id: "fake-notes") == JSPath.join(w.paths.dataRoot, "workspace/knowledge/tools/fake-notes.md"))
      #expect(String(try FS.stat(state).mode & 0o777, radix: 8) == "700")
      let record = try JSONParser.parse(try FS.readText(ToolLayout.recordFile(w.paths, id: "fake-notes")))
      #expect(record == ["version": "1.0.0", "settings": ["script": [.string(script)]], "read": ["notes_search", "notes_get"], "approval": []])
      #expect(String(try FS.stat(ToolLayout.recordFile(w.paths, id: "fake-notes")).mode & 0o777, radix: 8) == "600")
      #expect(!FS.exists(w.paths.configFile), "the app saves the config, not this command")
      #expect((await w.inspect(root))["package"]?["installed"] == "1.0.0")
    }

    @Test("install: the owner's choice of tools (read only from read; approval from either; not both; a preflight tool never an approval one; at least one)")
    func toolChoice() async throws {
      let w = try ToolWorld()
      defer { w.remove() }
      let root = try w.package()
      let script = try w.script(w.notesTools)
      func refused(_ read: [String]?, _ approval: [String]?) async -> [String] { problems(await w.install(root, sets: ["script": script], read: read, approval: approval)) }
      #expect(await refused(nil, nil) == ["도구를 하나 이상 골라 주세요 (--read, --approval)"])
      #expect(await refused(["nope"], nil) == ["--read nope: 패키지가 읽기 도구로 선언하지 않았어요"])
      #expect(await refused(nil, ["nope"]) == ["--approval nope: 패키지에 없는 도구예요"])
      #expect(await refused(["notes_get"], ["notes_get"]) == ["notes_get: 읽기와 승인 후 실행 중 하나만 골라 주세요"])
      #expect(!FS.exists(ToolLayout.installDir(w.paths, id: "fake-notes")))
      let stricter = await w.install(root, sets: ["script": script], read: ["notes_search"], approval: ["notes_get"])
      #expect(stricter["server"]?["tools"] == ["notes_search"] && stricter["server"]?["approvalTools"] == ["notes_get"], "a read tool may wait for ✅")
      let tx = try w.txPackage()
      let txScript = try w.script(w.txTools, name: "tx")
      let txRefused = await w.install(tx, sets: ["script": txScript], read: ["send_tx"])
      #expect(problems(txRefused) == ["--read send_tx: 패키지가 읽기 도구로 선언하지 않았어요"], "an approval tool never becomes a read one")
      let txOK = await w.install(tx, sets: ["script": txScript], approval: ["send_tx"])
      #expect(txOK["server"]?["preflight"] == ["send_tx": "simulate_tx"] && txOK["server"]?["secretEnv"] == ["FAKE_TX_KEY_FILE", "FAKE_TX_CREDENTIAL", "FAKE_TX_NOTE"])
      #expect(txOK["secrets"]?.arrayValue?.first == ["env": "FAKE_TX_KEY_FILE", "label": "서명 키 파일", "kind": "file", "required": true])
      // A preflight tool chosen to wait for ✅ itself.
      let pf = try w.package(["tools": ["read": ["notes_search"], "approval": ["notes_put"], "preflight": ["notes_put": "notes_search"]]])
      #expect(problems(await w.install(pf, sets: ["script": script], approval: ["notes_put", "notes_search"])) == [
        "notes_search: notes_put의 사전 확인 도구라 승인 후 실행으로 고를 수 없어요"
      ])
    }

    @Test("reinstall replaces the older version (its files gone) and keeps the state folder; a hand-written server with the same id is never replaced")
    func reinstall() async throws {
      let w = try ToolWorld()
      defer { w.remove() }
      let script = try w.script(w.notesTools)
      let root = try w.package()
      try FS.writeFile(JSPath.join(root, "old-only.txt"), "v1")
      #expect((await w.install(root, sets: ["script": script], read: ["notes_search"]))["ok"] == true)
      let state = ToolLayout.stateDir(w.paths, id: "fake-notes")
      try FS.writeFile(JSPath.join(state, "cache.json"), "{}")
      let v2 = try w.package(["version": "1.1.0", "guide": nil], guide: false)
      #expect((await w.inspect(v2))["package"]?["installed"] == "1.0.0")
      #expect((await w.install(v2, sets: ["script": script], read: ["notes_search"]))["ok"] == true)
      let dest = ToolLayout.installDir(w.paths, id: "fake-notes")
      #expect(!FS.exists(JSPath.join(dest, "old-only.txt")) && ToolLayout.installed(w.paths, id: "fake-notes")?.version == "1.1.0")
      #expect(FS.exists(JSPath.join(state, "cache.json")), "state kept")
      #expect(!FS.exists(ToolLayout.guideFile(w.paths, id: "fake-notes")), "the new version has no guide: the old one is gone")
      #expect(try FS.readdir(ToolLayout.toolsDir(w.paths)) == ["fake-notes"], "no scratch copies left")
      try FS.mkdirp(w.paths.configDir)
      try FS.writeFile(w.paths.configFile, JSONWriter.stringify(["mcpServers": ["fake-notes": ["command": "~/bin/fake-notes-by-hand", "tools": ["notes_search"]]]]))
      #expect(problems(await w.install(v2, sets: ["script": script], read: ["notes_search"])) == [
        "설정에 같은 id(fake-notes)의 MCP 서버가 이미 있어요 · 이 패키지로 설치한 서버가 아니라 바꾸지 않아요"
      ])
    }

    @Test("the installed folder (list's path) inspects again and installs again with new settings (state kept); another data root's folder is no package")
    func installedFolder() async throws {
      let w = try ToolWorld()
      defer { w.remove() }
      let script = try w.script(w.notesTools)
      #expect((await w.install(try w.package(), sets: ["script": script], read: ["notes_search"]))["ok"] == true)
      let state = ToolLayout.stateDir(w.paths, id: "fake-notes")
      try FS.writeFile(JSPath.join(state, "cache.json"), "{}")
      let path = try #require((await w.run(ToolCommand.Options(sub: .list)))["tools"]?.arrayValue?.first?["path"]?.stringValue)
      let r = await w.inspect(path)
      #expect(r["ok"] == true && problems(r) == [])
      #expect(r["package"]?["installed"] == "1.0.0" && r["package"]?["settings"]?.arrayValue?.first?["key"] == "script" && r["package"]?["guide"] == true)
      let other = try w.script(w.notesTools, name: "mcp-2")
      let again = await w.install(path, sets: ["script": other], read: ["notes_search", "notes_get"])
      #expect(again["ok"] == true)
      #expect(again["server"]?["args"] == ["mcp", .string(other)] && again["server"]?["tools"] == ["notes_search", "notes_get"])
      #expect(again["server"]?["command"] == .string(JSPath.join(path, "bin/fake-notes-mcp")))
      let record = try JSONParser.parse(try FS.readText(ToolLayout.recordFile(w.paths, id: "fake-notes")))
      #expect(record["settings"] == ["script": [.string(other)]] && record["read"] == ["notes_search", "notes_get"])
      #expect(FS.exists(JSPath.join(state, "cache.json")) && FS.exists(ToolLayout.guideFile(w.paths, id: "fake-notes")))
      #expect(try FS.readdir(ToolLayout.toolsDir(w.paths)) == ["fake-notes"], "no scratch copies left")
      #expect(await w.probe(path, sets: ["script": other])["ok"] == true)
      let elsewhere = try ToolWorld()
      defer { elsewhere.remove() }
      #expect(await elsewhere.inspect(path) == [
        "ok": false, "error": "도구 패키지가 아니에요 · <id>.slackmetool 폴더나 그 폴더 하나만 담은 zip을 골라 주세요",
        "problems": ["도구 패키지가 아니에요 · <id>.slackmetool 폴더나 그 폴더 하나만 담은 zip을 골라 주세요"],
      ])
    }

    @Test("remove: the package and its guide go, the state folder stays; removing again is ok:false")
    func remove() async throws {
      let w = try ToolWorld()
      defer { w.remove() }
      let root = try w.package()
      #expect((await w.install(root, sets: ["script": try w.script(w.notesTools)], read: ["notes_get"]))["ok"] == true)
      #expect(await w.run(ToolCommand.Options(sub: .remove, target: "fake-notes")) == ["ok": true])
      #expect(!FS.exists(ToolLayout.installDir(w.paths, id: "fake-notes")) && !FS.exists(ToolLayout.guideFile(w.paths, id: "fake-notes")))
      #expect(FS.exists(ToolLayout.stateDir(w.paths, id: "fake-notes")))
      #expect(await w.run(ToolCommand.Options(sub: .remove, target: "fake-notes")) == [
        "ok": false, "error": "설치된 도구가 아니에요: fake-notes", "problems": ["설치된 도구가 아니에요: fake-notes"],
      ])
    }

    @Test("list: configured (the config runs this package), commandOk, settingsMissing (from install's record), secretsMissing (.env: required ones, key files that are not there)")
    func list() async throws {
      let w = try ToolWorld()
      defer { w.remove() }
      #expect(await w.list() == [])
      let script = try w.script(w.notesTools)
      let notes = await w.install(try w.package(), sets: ["script": script], read: ["notes_search"])
      let tx = await w.install(try w.txPackage(), sets: ["script": try w.script(w.txTools, name: "tx")], approval: ["send_tx"])
      let first = await w.list()
      #expect(first.map { $0["id"] } == ["fake-notes", "fake-tx"])
      #expect(first[0] == [
        "id": "fake-notes", "name": "Fake Notes", "version": "1.0.0", "description": "Reads invented notes.",
        "path": .string(ToolLayout.installDir(w.paths, id: "fake-notes")), "configured": false, "commandOk": true, "settingsMissing": [], "secretsMissing": [],
      ])
      #expect(first[1]["secretsMissing"] == ["FAKE_TX_KEY_FILE", "FAKE_TX_CREDENTIAL"], "required ones; the optional note is not missing")
      try FS.mkdirp(w.paths.configDir)
      try FS.writeFile(w.paths.configFile, JSONWriter.stringify(["mcpServers": ["fake-notes": try #require(notes["server"]), "fake-tx": try #require(tx["server"])]]))
      let key = JSPath.join(w.home, "keys", "fake.pem")
      try FS.writeFile(w.paths.envFile, "FAKE_TX_KEY_FILE=~/keys/fake.pem\nFAKE_TX_CREDENTIAL=fake-credential-0000\nFAKE_TX_NOTE=~/nowhere\n", mode: 0o600)
      var now = await w.list()
      #expect(now.map { $0["configured"] } == [true, true])
      #expect(now[1]["secretsMissing"] == ["FAKE_TX_KEY_FILE"], "a key file that is not there")
      try FS.mkdirp(JSPath.dirname(key))
      try FS.writeFile(key, "FAKE KEY")
      now = await w.list()
      #expect(now[1]["secretsMissing"] == [] && now[1]["settingsMissing"] == [])
      #expect(chmod(JSPath.join(ToolLayout.installDir(w.paths, id: "fake-notes"), "bin/fake-notes-mcp"), 0o644) == 0)
      FS.rm(ToolLayout.recordFile(w.paths, id: "fake-notes"))
      now = await w.list()
      #expect(now[0]["commandOk"] == false && now[0]["settingsMissing"] == ["script"], "no record: its required settings are missing")
      for t in now {
        let line = JSONWriter.stringify(t)
        #expect(!line.contains("fake-credential-0000") && !line.contains("keys/fake.pem"), "no value is printed")
      }
    }
  }
}

// MARK: - app-save secrets, LocalPack and the binary

extension ToolProcessTests {
  @Suite("app-save secrets, LocalPack readiness and the built slackme-bot tool")
  struct SaveAndBinary {
    @Test("end to end: install → app-save config (the entry passes the real loader) → app-save secrets → list configured with nothing missing → LocalPack ready")
    func endToEnd() async throws {
      let s = try SaveWorld()
      defer { s.remove() }
      #expect((await s.save(SaveWorld.initOp)).0["ok"] == true)
      let w = try ToolWorld(paths: s.paths, home: s.home)
      defer { w.remove() }
      let txScript = try w.script(w.txTools, name: "tx")
      let r = await w.install(try w.txPackage(), sets: ["script": txScript], approval: ["send_tx"])
      let server = try #require(r["server"])
      let base = sha256Hex(bytes: try FS.readFile(s.config))
      let saved = await s.save([
        "kind": "config", "mode": "patch", "baseSha": .string(base), "changes": [["path": ["mcpServers", "fake-tx"], "value": server]],
        "confirmedPaths": ["mcpServers"],
      ])
      #expect(saved.0["ok"] == true, "\(saved.0)")
      let cfg = try ConfigLoader.load(file: s.config)
      #expect(cfg.mcpServers.map(\.id) == ["fake-tx"] && cfg.mcpServers[0].secretEnv == ["FAKE_TX_KEY_FILE", "FAKE_TX_CREDENTIAL", "FAKE_TX_NOTE"])

      func pack() async throws -> LocalPack {
        let p = await LocalPack.load(cfg: try ConfigLoader.load(file: s.config), paths: s.paths, env: w.env(), home: s.home, log: { _ in })
        return try #require(p as? LocalPack)
      }
      #expect(try await pack().health().status == [StatusLine(label: "fake-tx", value: "키 파일 없음 (FAKE_TX_KEY_FILE)", warn: true)])

      let key = JSPath.join(s.home, "keys", "fake-signer.pem")
      try FS.mkdirp(JSPath.dirname(key))
      try FS.writeFile(key, "0xFAKEKEY00112233445566778899aabbccdd\n", mode: 0o600)
      let (missing, missingRaw) = await s.save(["kind": "secret", "key": "FAKE_TX_KEY_FILE", "value": "~/keys/nowhere.pem"])
      #expect(missing == ["ok": false, "error": "키 파일을 찾지 못했어요 · 이 맥에 있는 파일의 전체 경로(/… 또는 ~/…)를 넣어 주세요"])
      #expect(!missingRaw.contains("nowhere"))
      #expect((await s.save(["kind": "secret", "key": "FAKE_TX_KEY_FILE", "value": "keys/fake-signer.pem"])).0["ok"] == false, "relative")
      #expect((await s.save(["kind": "secret", "key": "FAKE_TX_KEY_FILE", "value": .string(JSPath.dirname(key))])).0["ok"] == false, "a folder")
      #expect((await s.save(["kind": "secret", "key": "FAKE_TX_KEY_FILE", "value": "~/keys/fake-signer.pem"])).0 == ["ok": true, "changed": ["FAKE_TX_KEY_FILE"]])
      #expect(try await pack().health().status == [StatusLine(label: "fake-tx", value: "키 없음 (FAKE_TX_CREDENTIAL)", warn: true)])

      let token = "fake-api-" + String(repeating: "0123456789", count: 2)
      let (ok, raw) = await s.save(["kind": "secret", "key": "FAKE_TX_CREDENTIAL", "value": .string(" \(token) ")])
      #expect(ok == ["ok": true, "changed": ["FAKE_TX_CREDENTIAL"]] && !raw.contains(token))
      #expect(JSRegex("^FAKE_TX_CREDENTIAL=\(token)$", "m").test(try s.text(".env")) && s.mode(".env") == "600")
      #expect(JSRegex("^APPROVER_USER_ID=U0FAKEUSER1$", "m").test(try s.text(".env")), "other keys kept")

      let listed = await w.list()
      #expect(listed.count == 1 && listed[0]["configured"] == true && listed[0]["commandOk"] == true, "\(listed)")
      #expect(listed[0]["secretsMissing"] == [] && listed[0]["settingsMissing"] == [])
      let p = try await pack()
      #expect(try await p.health().status == [StatusLine(label: "fake-tx", value: "준비됨 · 승인 후 실행 1개")])
      #expect(p.info.secretFileEnvs == ["FAKE_TX_KEY_FILE", "FAKE_TX_CREDENTIAL", "FAKE_TX_NOTE"])
      let known = Egress.knownSecrets(env: w.env(), secretFileEnvs: p.info.secretFileEnvs, home: s.home)
      #expect(known.contains(token) && known.contains("0xFAKEKEY00112233445566778899aabbccdd"), "the value secret (its name says no TOKEN) and the key file's content are known secrets")
      #expect(Egress.problem("here it is \(token)", secrets: known, privateTerms: []) == "known-secret")
    }

    @Test("app-save secret: only keys in a configured secretEnv, never a reserved or lower-case one; one line without quotes; a hand-written server's first secretEnv is a key file")
    func secretRules() async throws {
      let s = try SaveWorld()
      defer { s.remove() }
      #expect((await s.save(SaveWorld.initOp)).0["ok"] == true)
      #expect((await s.save(["kind": "secret", "key": "FAKE_SIGNER_PIN", "value": "1234"])).0 == ["ok": false, "error": "저장할 수 없는 항목이에요"], "not configured")
      let base = sha256Hex(bytes: try FS.readFile(s.config))
      let server: JSONValue = ["command": "~/bin/fake-mcp-tx", "secretEnv": ["FAKE_SIGNER_KEY_FILE", "FAKE_SIGNER_PIN", "APPROVER_USER_ID", "fake_lower"], "approvalTools": ["send_tx"]]
      let saved = await s.save([
        "kind": "config", "mode": "patch", "baseSha": .string(base), "changes": [["path": ["mcpServers", "fake-tx"], "value": server]], "confirmedPaths": ["mcpServers"],
      ])
      #expect(saved.0["ok"] == true, "\(saved.0)")
      let before = try s.text(".env")
      for key in ["APPROVER_USER_ID", "fake_lower", "SLACK_BOT_TOKEN", "HOME"] {
        #expect((await s.save(["kind": "secret", "key": .string(key), "value": "U0FAKEOTHER"])).0 == ["ok": false, "error": "저장할 수 없는 항목이에요"], "\(key)")
      }
      #expect(try s.text(".env") == before, "the approver is never changed through this door")
      for bad in ["12\n34", "a\"b", "a\\b", "a\u{7}b"] {
        let (r, raw) = await s.save(["kind": "secret", "key": "FAKE_SIGNER_PIN", "value": .string(bad)])
        #expect(r == ["ok": false, "error": "값은 한 줄로, 따옴표(\")와 역슬래시(\\) 없이 넣어 주세요"] && !raw.contains("34"), "\(bad)")
      }
      #expect((await s.save(["kind": "secret", "key": "FAKE_SIGNER_PIN", "value": " "])).0 == ["ok": false, "error": "값이 비어 있어요"])
      #expect((await s.save(["kind": "secret", "key": "FAKE_SIGNER_PIN", "value": "pin with space #1"])).0["ok"] == true)
      var env: [String: String] = [:]
      Dotenv.populate(&env, fileText: try s.text(".env"))
      #expect(env["FAKE_SIGNER_PIN"] == "pin with space #1", "dotenv reads it back as it was given")
      #expect((await s.save(["kind": "secret", "key": "FAKE_SIGNER_KEY_FILE", "value": "0xNOTAPATH"])).0["ok"] == false, "the first secretEnv of a hand-written server is a key file")
      let key = JSPath.join(s.home, "fake.key")
      try FS.writeFile(key, "FAKE")
      #expect((await s.save(["kind": "secret", "key": "FAKE_SIGNER_KEY_FILE", "value": .string(key)])).0["ok"] == true)
    }

    @Test("the built slackme-bot: tool prints exactly one JSON line (exit 0); usage errors and a missing data root exit 2 with nothing on stdout; help lists it")
    func builtBinary() async throws {
      guard let bot = TestProducts.executable("slackme-bot") else {
        Issue.record("slackme-bot is not built (swift build first)")
        return
      }
      let w = try ToolWorld()
      defer { w.remove() }
      let code = JSPath.join(w.base, "code")
      try FS.mkdirp(code)
      let env = ["PATH": "/usr/bin:/bin", "HOME": w.home, "SLACKME_CODE_ROOT": code, "LANG": "en_US.UTF-8", "TMPDIR": w.base + "/"]
      func run(_ args: [String]) async throws -> ProcessResult {
        try await ProcessRunner.run(ProcessSpec(bot, args, environment: env, cwd: w.base, timeout: .seconds(60), registry: nil))
      }
      let root = try w.package()
      let script = try w.script(w.notesTools)
      for args in [
        ["tool", "list", "--data-root", w.paths.dataRoot], ["tool", "inspect", root], ["tool", "probe", root, "--set", "script=\(script)", "--data-root", w.paths.dataRoot],
        ["tool", "install", root, "--set", "script=\(script)", "--read", "notes_search,notes_get", "--data-root", w.paths.dataRoot],
        ["tool", "remove", "fake-notes", "--data-root", w.paths.dataRoot], ["tool", "remove", "fake-notes", "--data-root", w.paths.dataRoot],
      ] {
        let r = try await run(args)
        #expect(r.exitCode == 0, "\(args): \(r.stderrText)")
        #expect(jsSplit(r.stdoutText, "\n") == [jsTrimEnd(r.stdoutText), ""], "one line, newline-terminated: \(r.stdoutText)")
        #expect((try? JSONParser.parse(r.stdoutText))?["ok"] != nil, "\(args): \(r.stdoutText)")
      }
      for args in [
        ["tool"], ["tool", "nope"], ["tool", "list", "extra"], ["tool", "inspect"], ["tool", "inspect", root, "--trust"], ["tool", "probe", root, "--set", "noequals"],
        ["tool", "install", root, "--read", "a", "--read", "b"], ["tool", "remove", "../etc"], ["tool", "probe", root, "--set"],
      ] {
        let u = try await run(args + ["--data-root", w.paths.dataRoot])
        #expect(u.exitCode == 2 && u.stdoutText.isEmpty && u.stderrText.contains("tool"), "\(args): \(u.stderrText)")
      }
      for args in [["tool", "list"], ["tool", "install", root, "--read", "notes_search"], ["tool", "remove", "fake-notes"], ["tool", "probe", root]] {
        let u = try await run(args)
        #expect(u.exitCode == 2 && u.stdoutText.isEmpty && u.stderrText.contains("데이터 폴더를 정해 주세요"), "\(args): \(u.stderrText)")
      }
      let help = try await run(["help"])
      #expect(help.stdoutText.contains("  tool  inspect <package> | probe <package>"))
    }
  }
}
