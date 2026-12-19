// The claude-hooks save op (plan §11.G) against a FIXTURE HOME only: never the real ~/.claude/settings.json. The old jq
// entry's shape is built from Sessions.swift's description of it (its command appends to the data root's queue).
import Darwin
import Foundation
import SlackMePack
import SlackMeTesting
import Testing

struct HooksWorld {
  let base: String
  let home: String
  let data: String
  let guardBinary: String
  /// Set only with a FAKE data root that does not exist (the real-shape fixture's): state lives in the temp dir.
  let stateDir: String?
  init(dataUnderHome: Bool = false, fakeDataRoot: String? = nil) throws {
    base = try TempDataRoot.makeTempDir("slackme-hooks-")
    home = JSPath.join(base, "home")
    data = fakeDataRoot ?? (dataUnderHome ? JSPath.join(home, "Library", "Application Support", "SlackMe") : JSPath.join(base, "data root"))
    stateDir = fakeDataRoot == nil ? nil : JSPath.join(base, "state")
    try FS.mkdirp(home)
    if fakeDataRoot == nil { try FS.mkdirp(data) }
    guardBinary = JSPath.join(base, "App.app", "Contents", "MacOS", "slackme-guard")
    try FS.mkdirp(JSPath.dirname(guardBinary))
    try FS.writeFile(guardBinary, "#!/bin/sh\nexit 0\n", mode: 0o755)
  }
  var settings: String { JSPath.join(home, ".claude", "settings.json") }
  var paths: Paths { Paths(codeRoot: TestRepo.root, dataRoot: data, stateDir: stateDir) }
  var queue: String { JSPath.join(data, "state", "claude-sessions.queue") }
  /// The jq hook as installed by hand before slackme-guard existed.
  var jq: String { "jq -c '{session_id, transcript_path, cwd, hook_event_name, reason, trigger, at: (now|floor)}' >> '\(queue)'" }
  var ours: String { HookCommand.sessionEvent(binary: guardBinary, dataRoot: data) }
  /// Our SessionStart command (the knowledge folder's pointer).
  var start: String { HookCommand.command(.sessionStart, binary: guardBinary, dataRoot: data) + " || true" }
  /// Our SessionStart entry: a group of its own, no matcher, timeout 5.
  var startGroup: JSONValue { ["hooks": [["type": "command", "command": .string(start), "timeout": 5]]] }

  func run(_ action: String, baseSha: String? = nil, guardBinary g: String? = nil) async -> JSObject {
    var op: JSObject = ["kind": "claude-hooks", "action": .string(action)]
    if let baseSha { op["baseSha"] = .string(baseSha) }
    let ctx = Save.Context(paths: paths, env: BotEnv(["HOME": home]), home: home, guardBinary: g ?? guardBinary)
    let line = await Save.handle(Array(JSONWriter.stringify(.object(op)).utf8), ctx)
    return (try? JSONParser.parse(line))?.objectValue ?? ["unparsed": .string(line)]
  }
  /// status, then the action with the sha status read.
  func act(_ action: String) async -> JSObject {
    let s = await run("status")
    return await run(action, baseSha: s["sha"]?.stringValue)
  }
  func json() throws -> JSONValue { try JSONParser.parse(try FS.readText(settings)) }
  func write(_ v: JSONValue, mode: mode_t = 0o644) throws {
    try FS.mkdirp(JSPath.dirname(settings), mode: 0o700)
    try FS.writeFile(settings, JSONWriter.stringify(v, indent: 2) + "\n", mode: mode)
    chmod(settings, mode)
  }
  func remove() { FS.rm(base, recursive: true) }
}

private func cmd(_ c: String) -> JSONValue { ["type": "command", "command": .string(c)] }

@Suite("claude-hooks save op")
struct ClaudeHooksTests {
  @Test("claude-hooks: status on an empty fixture HOME sees nothing; install creates the file (0600) with all three entries")
  func emptyHome() async throws {
    let w = try HooksWorld()
    defer { w.remove() }
    let s = await w.run("status")
    #expect(s["ok"] == true && s["sha"]?.stringValue == sha256Hex(""), "a missing file reads as empty")
    #expect(s["hooks"]?["events"] == ["SessionEnd": "none", "PreCompact": "none", "SessionStart": "none"])
    #expect(s["hooks"]?["installed"] == false && s["hooks"]?["old"] == 0 && s["hooks"]?["binaryExists"] == true)
    #expect(!FS.exists(JSPath.join(w.home, ".claude")), "status writes nothing")
    let stale = await w.run("install", baseSha: "stale")
    #expect(stale["conflict"] == true && stale["ok"] == false)
    let r = await w.run("install", baseSha: sha256Hex(""))
    #expect(r["ok"] == true && r["changed"] == ["SessionEnd", "PreCompact", "SessionStart"], "\(r)")
    #expect(String(try FS.stat(w.settings).mode & 0o777, radix: 8) == "600")
    #expect(String(try FS.stat(JSPath.join(w.home, ".claude")).mode & 0o777, radix: 8) == "700")
    let entry: JSONValue = ["hooks": [["type": "command", "command": .string(w.ours), "timeout": 5]]]
    #expect(try w.json() == ["hooks": ["SessionEnd": [entry], "PreCompact": [entry], "SessionStart": [w.startGroup]]])
    #expect(r["sha"]?.stringValue == sha256Hex(bytes: try FS.readFile(w.settings)))
    #expect(
      r["hooks"]?["installed"] == true && r["hooks"]?["events"] == ["SessionEnd": "installed", "PreCompact": "installed", "SessionStart": "installed"])
    // remove: everything it made goes, an empty object stays.
    let gone = await w.act("remove")
    let left = try FS.readText(w.settings)
    #expect(gone["changed"] == ["SessionEnd", "PreCompact", "SessionStart"] && left == "{}\n")
  }

  @Test("claude-hooks: install replaces the old jq entry in place; other hooks, env and key order stay; backed up; mode kept; nothing echoed")
  func replacesOld() async throws {
    let w = try HooksWorld()
    defer { w.remove() }
    let secret = "xoxp-FAKE-1234567890-abcdef"
    try w.write(
      [
        "env": ["SOME_TOKEN": .string(secret)],
        "hooks": [
          "PreToolUse": [["matcher": "Bash", "hooks": [cmd("echo other-tool")]]],
          "SessionEnd": [["hooks": [cmd(w.jq), cmd("other-session-end-tool")]]],
          "PreCompact": [["hooks": [cmd(w.jq)]]],
        ],
        "model": "opus",
      ], mode: 0o640)
    let before = try FS.readFile(w.settings)
    let s = await w.run("status")
    #expect(s["hooks"]?["events"] == ["SessionEnd": "old", "PreCompact": "old", "SessionStart": "none"] && s["hooks"]?["old"] == 2)
    let r = await w.run("install", baseSha: s["sha"]?.stringValue)
    #expect(r["ok"] == true && r["changed"] == ["SessionEnd", "PreCompact", "SessionStart"], "\(r)")
    let ours: JSONValue = ["type": "command", "command": .string(w.ours), "timeout": 5]
    #expect(
      try w.json() == [
        "env": ["SOME_TOKEN": .string(secret)],
        "hooks": [
          "PreToolUse": [["matcher": "Bash", "hooks": [cmd("echo other-tool")]]],
          "SessionEnd": [["hooks": [ours, cmd("other-session-end-tool")]]],
          "PreCompact": [["hooks": [ours]]],
          "SessionStart": [w.startGroup],
        ],
        "model": "opus",
      ])
    #expect(String(try FS.stat(w.settings).mode & 0o777, radix: 8) == "640", "mode kept")
    let edits = JSPath.join(w.data, "state", "edits")
    let backups = try FS.readdir(edits).filter { $0.hasPrefix("claude-settings-") && $0.hasSuffix(".bak") }
    #expect(backups.count == 1)
    #expect(try FS.readFile(JSPath.join(edits, backups[0])) == before, "the previous bytes")
    #expect(String(try FS.stat(JSPath.join(edits, backups[0])).mode & 0o777, radix: 8) == "600")
    for reply in [s, r] {
      let text = JSONWriter.stringify(.object(reply))
      #expect(!text.contains(secret) && !text.contains("other-session-end-tool") && !text.contains("echo other-tool"), "never the file's contents")
    }
  }

  // REVIEW-W2 addendum L12
  @Test("claude-hooks: an old entry under a matcher (PreCompact \"auto\") is taken out and ours gets a group of its own; ours under a matcher is not \"installed\"")
  func matcherGroups() async throws {
    let w = try HooksWorld()
    defer { w.remove() }
    try w.write([
      "hooks": [
        "SessionEnd": [["matcher": "clear", "hooks": [cmd(w.jq), cmd("other-clear-tool")]]],
        "PreCompact": [["matcher": "auto", "hooks": [cmd(w.jq)]]],
      ]
    ])
    #expect(await w.act("install")["changed"] == ["SessionEnd", "PreCompact", "SessionStart"])
    let ours: JSONValue = ["hooks": [["type": "command", "command": .string(w.ours), "timeout": 5]]]
    #expect(
      try w.json() == [
        "hooks": ["SessionEnd": [["matcher": "clear", "hooks": [cmd("other-clear-tool")]], ours], "PreCompact": [ours], "SessionStart": [w.startGroup]]
      ])
    #expect(await w.run("status")["hooks"]?["installed"] == true)
    // Ours under a matcher (by hand, or an older install) runs for some events only: not installed; install moves it.
    let limited: JSONValue = ["matcher": "auto", "hooks": [["type": "command", "command": .string(w.ours), "timeout": 5]]]
    try w.write(["hooks": ["SessionEnd": [ours], "PreCompact": [limited], "SessionStart": [w.startGroup]]])
    let s = await w.run("status")
    #expect(
      s["hooks"]?["installed"] == false && s["hooks"]?["events"] == ["SessionEnd": "installed", "PreCompact": "old", "SessionStart": "installed"])
    #expect(await w.act("install")["changed"] == ["PreCompact"])
    #expect(try w.json() == ["hooks": ["SessionEnd": [ours], "PreCompact": [ours], "SessionStart": [w.startGroup]]])
    #expect(await w.run("status")["hooks"]?["installed"] == true)
  }

  @Test("claude-hooks: install again changes nothing; remove takes ours out, dropping only the groups and lists it emptied")
  func idempotentAndRemove() async throws {
    let w = try HooksWorld()
    defer { w.remove() }
    try w.write(["hooks": ["SessionEnd": [["hooks": [cmd(w.jq), cmd("other-session-end-tool")]]], "PreCompact": [["hooks": [cmd(w.jq)]]], "Stop": [["hooks": []]]]])
    #expect(await w.act("install")["ok"] == true)
    let snapshot = try FS.readFile(w.settings)
    let again = await w.act("install")
    let now = try FS.readFile(w.settings)
    #expect(again["ok"] == true && again["changed"] == [] && now == snapshot, "no write")
    #expect(try FS.readdir(JSPath.join(w.data, "state", "edits")).filter { $0.hasSuffix(".bak") }.count == 1, "no second backup")
    let r = await w.act("remove")
    #expect(r["ok"] == true && r["changed"] == ["SessionEnd", "PreCompact", "SessionStart"])
    #expect(try w.json() == ["hooks": ["SessionEnd": [["hooks": [cmd("other-session-end-tool")]]], "Stop": [["hooks": []]]]], "PreCompact emptied by us: gone; an empty group it did not empty stays")
    #expect(r["hooks"]?["events"] == ["SessionEnd": "none", "PreCompact": "none", "SessionStart": "none"])
    #expect(await w.act("remove")["changed"] == [], "nothing left to remove")
  }

  @Test("claude-hooks: a hook pointing at a missing binary is reported and repointed; another data root's hook is left alone")
  func missingBinary() async throws {
    let w = try HooksWorld()
    defer { w.remove() }
    let gone = HookCommand.sessionEvent(binary: "/Volumes/Old/SlackMe.app/Contents/MacOS/slackme-guard", dataRoot: w.data)
    let other = HookCommand.sessionEvent(binary: w.guardBinary, dataRoot: "/Volumes/Other/other root")
    let elsewhere = JSPath.join(w.base, "Other.app", "Contents", "MacOS", "slackme-guard")
    try FS.mkdirp(JSPath.dirname(elsewhere))
    try FS.writeFile(elsewhere, "#!/bin/sh\n", mode: 0o755)
    let moved = HookCommand.sessionEvent(binary: elsewhere, dataRoot: w.data)
    try w.write(["hooks": ["SessionEnd": [["hooks": [cmd(gone)]], ["hooks": [cmd(other)]]], "PreCompact": [["hooks": [cmd(moved)]]]]])
    let s = await w.run("status")
    #expect(s["hooks"]?["events"] == ["SessionEnd": "missing-binary", "PreCompact": "other-binary", "SessionStart": "none"])
    #expect(await w.act("install")["ok"] == true)
    let ours: JSONValue = ["type": "command", "command": .string(w.ours), "timeout": 5]
    #expect(try w.json() == ["hooks": ["SessionEnd": [["hooks": [ours]], ["hooks": [cmd(other)]]], "PreCompact": [["hooks": [ours]]], "SessionStart": [w.startGroup]]])
    #expect(await w.run("status")["hooks"]?["installed"] == true)
  }

  @Test("claude-hooks: the old entry is found by its queue path however it is spelled (~, $HOME)")
  func spellings() async throws {
    let w = try HooksWorld(dataUnderHome: true)
    defer { w.remove() }
    let rel = "/Library/Application Support/SlackMe/state/claude-sessions.queue"
    let tilde = "jq -c . >> ~\(rel.replacingOccurrences(of: " ", with: "\\ "))"
    let dollar = "jq -c . >> \"$HOME\(rel)\""
    try w.write(["hooks": ["SessionEnd": [["hooks": [cmd(tilde)]]], "PreCompact": [["hooks": [cmd(dollar)]]], "Notification": [["hooks": [cmd("jq -c . >> /tmp/elsewhere.queue")]]]]])
    #expect(await w.run("status")["hooks"]?["events"] == ["SessionEnd": "old", "PreCompact": "old", "SessionStart": "none"])
    #expect(await w.act("install")["ok"] == true)
    #expect(try w.json()["hooks"]?["Notification"] == [["hooks": [cmd("jq -c . >> /tmp/elsewhere.queue")]]], "another queue is not ours")
  }

  @Test("claude-hooks: what it cannot read is refused without echoing it; hooks of an unexpected shape are refused")
  func refusals() async throws {
    let w = try HooksWorld()
    defer { w.remove() }
    try FS.mkdirp(JSPath.dirname(w.settings))
    try FS.writeFile(w.settings, "{\"env\": {\"X\": \"secret-FAKE-value\"}, oops")
    let bad = await w.run("status")
    #expect(bad["ok"] == false && !JSONWriter.stringify(.object(bad)).contains("FAKE"))
    try w.write(["hooks": []])
    #expect(await w.run("status")["hooks"]?["events"] == ["SessionEnd": "none", "PreCompact": "none", "SessionStart": "none"], "status reads what it can")
    #expect(await w.act("install")["error"]?.stringValue?.contains("hooks 형식이 예상과 달라요") == true)
    try w.write(["hooks": ["SessionEnd": ["not": "a list"]]])
    #expect(await w.act("install")["ok"] == false)
    #expect(await w.act("remove")["ok"] == false)
    #expect(await w.run("nope")["error"] == "알 수 없는 요청")
  }

  @Test("claude-hooks: install needs the guard binary; disableAllHooks is reported")
  func guardAndDisabled() async throws {
    let w = try HooksWorld()
    defer { w.remove() }
    try w.write(["disableAllHooks": true])
    let s = await w.run("status")
    #expect(s["hooks"]?["warnings"] == ["disableAllHooks"])
    let missing = JSPath.join(w.base, "nowhere", "slackme-guard")
    let r = await w.run("install", baseSha: s["sha"]?.stringValue, guardBinary: missing)
    #expect(r["ok"] == false && r["error"]?.stringValue?.hasPrefix("slackme-guard를 찾지 못했어요") == true)
    #expect(try w.json() == ["disableAllHooks": true], "nothing written")
  }

  @Test("claude-hooks: a symlinked settings.json keeps its link; its target is rewritten")
  func symlink() async throws {
    let w = try HooksWorld()
    defer { w.remove() }
    let dotfiles = JSPath.join(w.base, "dotfiles", "claude-settings.json")
    try FS.mkdirp(JSPath.dirname(dotfiles))
    try FS.writeFile(dotfiles, "{\n  \"model\": \"opus\"\n}")
    try FS.mkdirp(JSPath.dirname(w.settings), mode: 0o700)
    try FileManager.default.createSymbolicLink(atPath: w.settings, withDestinationPath: dotfiles)
    #expect(await w.act("install")["ok"] == true)
    var st = Darwin.stat()
    #expect(lstat(w.settings, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK, "still a link")
    let text = try FS.readText(dotfiles)
    #expect(text.contains("session-event") && !text.hasSuffix("\n"), "no trailing newline added where there was none")
  }

  @Test("claude-hooks: our entry is the Kit's session hook exactly (no matcher, timeout 5, || true, parses back)")
  func entryShape() async throws {
    let w = try HooksWorld()
    defer { w.remove() }
    let s = await w.run("status")
    let spec = HookSpec(event: "SessionEnd", matcher: "", command: w.ours, timeout: HookCommand.sessionEventTimeout, onFailure: nil)
    let kit = try JSONParser.parse(HookCommand.settingsJSON([spec]))
    #expect(s["hooks"]?["entry"] == kit["hooks"]?["SessionEnd"]?[0])
    #expect(s["hooks"]?["command"]?.stringValue == w.ours && w.ours.hasSuffix(" || true") && s["hooks"]?["timeout"] == 5)
    let parsed = try #require(HookCommand.parse(w.ours))
    #expect(parsed.sub == .sessionEvent && parsed.dataRoot == w.data && parsed.binary == w.guardBinary)
  }
}

extension JSONValue {
  /// `v[i]` for an array (nil otherwise).
  fileprivate subscript(_ i: Int) -> JSONValue? {
    guard let a = arrayValue, i >= 0, i < a.count else { return nil }
    return a[i]
  }
}
