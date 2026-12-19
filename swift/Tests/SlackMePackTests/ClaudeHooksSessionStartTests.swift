// private/knowledge-hub §3.3 (K): the claude-hooks op's third entry, SessionStart (session-start, no matcher, timeout
// 5, a group of its own at the end), against a FIXTURE HOME only. The real-shape fixture (fake values, the owner's
// key layout: SessionStart already holds two other tools' groups, SessionEnd / PreCompact hold exactly the bot's
// session-event entry) is used with its FAKE data root as the op's data root (state in the temp dir) and its guard
// path swapped for the temp world's executable one, so its two entries are ours and installed, as on the owner's Mac.
import Foundation
import SlackMePack
import SlackMeTesting
import Testing

private typealias Fixture = ClaudeHooksRealShapeFixture

/// A world holding the real-shape fixture as ~/.claude/settings.json (raw text, its own formatting); `before` is it parsed.
private func realShape(disableAllHooks: Bool = false) throws -> (world: HooksWorld, before: JSONValue) {
  let w = try HooksWorld(fakeDataRoot: Fixture.dataRoot)
  var text = Fixture.json.replacingOccurrences(of: Fixture.guardPath, with: w.guardBinary)
  if disableAllHooks { text = text.replacingOccurrences(of: "\"advisorModel\"", with: "\"disableAllHooks\": true,\n  \"advisorModel\"") }
  try FS.mkdirp(JSPath.dirname(w.settings), mode: 0o700)
  try FS.writeFile(w.settings, text, mode: 0o600)
  return (w, try JSONParser.parse(text))
}

/// `v` with `hooks[event]` set (nil: removed); every other key keeps its place.
private func withHooks(_ v: JSONValue, _ event: String, _ groups: JSONValue?) -> JSONValue {
  guard case var .object(root) = v, case var .object(hooks)? = root["hooks"] else { return v }
  hooks[event] = groups
  root["hooks"] = .object(hooks)
  return .object(root)
}

private func stringify(_ v: JSONValue?) -> String { v.map { JSONWriter.stringify($0) } ?? "<missing>" }

private func cmd(_ c: String) -> JSONValue { ["type": "command", "command": .string(c)] }

extension JSONValue {
  /// `v[i]` for an array (nil otherwise).
  fileprivate subscript(_ i: Int) -> JSONValue? {
    guard let a = arrayValue, i >= 0, i < a.count else { return nil }
    return a[i]
  }
}

@Suite("claude-hooks SessionStart")
struct ClaudeHooksSessionStartTests {
  @Test("real shape: status 2 of 3; install adds only SessionStart, as a group of its own at the end; everything else byte-identical")
  func realShapeInstall() async throws {
    let (w, before) = try realShape()
    defer { w.remove() }
    let s = await w.run("status")
    #expect(s["ok"] == true && s["hooks"]?["events"] == ["SessionEnd": "installed", "PreCompact": "installed", "SessionStart": "none"], "\(s)")
    #expect(s["hooks"]?["installed"] == false && s["hooks"]?["old"] == 0 && s["hooks"]?["binaryExists"] == true)
    let r = await w.run("install", baseSha: s["sha"]?.stringValue)
    #expect(r["ok"] == true && r["changed"] == ["SessionStart"], "\(r)")
    #expect(r["hooks"]?["installed"] == true && r["hooks"]?["events"] == ["SessionEnd": "installed", "PreCompact": "installed", "SessionStart": "installed"])
    let foreign = try #require(before["hooks"]?["SessionStart"]?.arrayValue)
    #expect(foreign.count == 2, "the fixture's two other-tool groups")
    let want = withHooks(before, "SessionStart", .array(foreign + [w.startGroup]))
    let after = try w.json()
    #expect(after == want, "only our group appended (key order is part of ==)")
    #expect(after.objectValue?.keys == before.objectValue?.keys && after["hooks"]?.objectValue?.keys == before["hooks"]?.objectValue?.keys)
    for i in 0..<2 { #expect(stringify(after["hooks"]?["SessionStart"]?[i]) == stringify(foreign[i]), "foreign group \(i) untouched") }
    for e in ["SessionEnd", "PreCompact"] { #expect(stringify(after["hooks"]?[e]) == stringify(before["hooks"]?[e]), "\(e) untouched") }
    // The written bytes: the whole object re-stringified (2 spaces), no newline added (the fixture ends without one).
    #expect(try FS.readText(w.settings) == JSONWriter.stringify(want, indent: 2))
    #expect(r["sha"]?.stringValue == sha256Hex(bytes: try FS.readFile(w.settings)))
    // A second install is a no-op: no write, no second backup.
    let snapshot = try FS.readFile(w.settings)
    let again = await w.act("install")
    let unchanged = try FS.readFile(w.settings) == snapshot
    #expect(again["ok"] == true && again["changed"] == [] && unchanged)
    let edits = JSPath.join(try #require(w.stateDir), "edits")
    #expect(try FS.readdir(edits).filter { $0.hasSuffix(".bak") }.count == 1)
    // Replies carry states and our own commands only, never another tool's command or a setting's value.
    for reply in [s, r, again] {
      let text = JSONWriter.stringify(.object(reply))
      #expect(!text.contains("FAKE-session-restore") && !text.contains("FAKE-rex-hook") && !text.contains("FAKE-value") && !text.contains("FAKE-statusline"))
    }
  }

  @Test("real shape: remove takes all three of ours and nothing else: the file is the fixture without them")
  func realShapeRemove() async throws {
    let (w, before) = try realShape()
    defer { w.remove() }
    #expect(await w.act("install")["changed"] == ["SessionStart"])
    let r = await w.act("remove")
    #expect(r["ok"] == true && r["changed"] == ["SessionEnd", "PreCompact", "SessionStart"], "\(r)")
    let want = withHooks(withHooks(before, "SessionEnd", nil), "PreCompact", nil)
    #expect(try w.json() == want, "the two events that held only ours are gone; SessionStart keeps the two other-tool groups")
    #expect(r["hooks"]?["events"] == ["SessionEnd": "none", "PreCompact": "none", "SessionStart": "none"] && r["hooks"]?["installed"] == false)
    #expect(await w.act("remove")["changed"] == [], "nothing left to remove")
    // Straight from the fixture (SessionStart never installed): only the two session-event entries go.
    let (w2, before2) = try realShape()
    defer { w2.remove() }
    #expect(await w2.act("remove")["changed"] == ["SessionEnd", "PreCompact"])
    #expect(try w2.json() == withHooks(withHooks(before2, "SessionEnd", nil), "PreCompact", nil))
  }

  @Test("real shape with disableAllHooks: reported as today; install still adds only SessionStart")
  func realShapeDisabled() async throws {
    let (w, before) = try realShape(disableAllHooks: true)
    defer { w.remove() }
    #expect(before["disableAllHooks"] == true)
    let s = await w.run("status")
    #expect(s["hooks"]?["warnings"] == ["disableAllHooks"] && s["hooks"]?["events"]?["SessionStart"] == "none")
    let r = await w.run("install", baseSha: s["sha"]?.stringValue)
    #expect(r["ok"] == true && r["changed"] == ["SessionStart"] && r["hooks"]?["warnings"] == ["disableAllHooks"])
    #expect(try w.json()["disableAllHooks"] == true)
  }

  @Test("base sha: stale, missing, or changed since status is a conflict; nothing is written")
  func conflict() async throws {
    let (w, _) = try realShape()
    defer { w.remove() }
    let raw = try FS.readFile(w.settings)
    let stale = await w.run("install", baseSha: "stale")
    #expect(stale["ok"] == false && stale["conflict"] == true && stale["currentSha"]?.stringValue == sha256Hex(bytes: raw))
    #expect(await w.run("install")["conflict"] == true, "no baseSha at all")
    let s = await w.run("status")
    try FS.writeFile(w.settings, raw + Array(" ".utf8))
    #expect(await w.run("install", baseSha: s["sha"]?.stringValue)["conflict"] == true)
    #expect(await w.run("remove", baseSha: s["sha"]?.stringValue)["conflict"] == true)
    #expect(try FS.readFile(w.settings) == raw + Array(" ".utf8), "nothing written")
    #expect(try FS.readdir(JSPath.join(try #require(w.stateDir), "edits")).filter { $0.hasSuffix(".bak") }.isEmpty, "no backup")
  }

  @Test("an old two-event install (what the previous op wrote) upgrades by adding only SessionStart; its text stays byte for byte")
  func upgradeTwoEventInstall() async throws {
    let w = try HooksWorld()
    defer { w.remove() }
    let entry: JSONValue = ["hooks": [["type": "command", "command": .string(w.ours), "timeout": 5]]]
    let old = JSONWriter.stringify(["hooks": ["SessionEnd": [entry], "PreCompact": [entry]]], indent: 2) + "\n"
    try FS.mkdirp(JSPath.dirname(w.settings), mode: 0o700)
    try FS.writeFile(w.settings, old, mode: 0o600)
    let s = await w.run("status")
    #expect(s["hooks"]?["installed"] == false && s["hooks"]?["events"] == ["SessionEnd": "installed", "PreCompact": "installed", "SessionStart": "none"])
    let r = await w.run("install", baseSha: s["sha"]?.stringValue)
    #expect(r["ok"] == true && r["changed"] == ["SessionStart"] && r["hooks"]?["installed"] == true, "\(r)")
    let now = try FS.readText(w.settings)
    #expect(now == JSONWriter.stringify(["hooks": ["SessionEnd": [entry], "PreCompact": [entry], "SessionStart": [w.startGroup]]], indent: 2) + "\n")
    let parsed = try JSONParser.parse(now)
    #expect(JSONWriter.stringify(withHooks(parsed, "SessionStart", nil), indent: 2) + "\n" == old, "without ours it is the old file")
  }

  @Test("SessionStart: ours under a matcher is moved to a group of its own; duplicates go; other tools' and other data roots' entries stay")
  func misplacedOurs() async throws {
    let w = try HooksWorld()
    defer { w.remove() }
    let otherRoot = HookCommand.command(.sessionStart, binary: w.guardBinary, dataRoot: "/Volumes/Other/other root") + " || true"
    let restore: JSONValue = ["matcher": "^(startup|resume)$", "hooks": [cmd("FAKE-restore.sh"), cmd(w.start)]]
    let groups: [JSONValue] = [
      restore,
      ["hooks": [cmd("FAKE-rex-hook --session-start"), cmd(w.ours)]],  // a session-event command is not SessionStart's entry
      ["hooks": [cmd(otherRoot)]],
    ]
    try w.write(["hooks": ["SessionStart": .array(groups), "SessionEnd": [["hooks": [cmd(w.start)]]]]])
    let s = await w.run("status")
    #expect(s["hooks"]?["events"] == ["SessionEnd": "none", "PreCompact": "none", "SessionStart": "old"] && s["hooks"]?["old"] == 1, "\(s)")
    #expect(await w.act("install")["changed"] == ["SessionEnd", "PreCompact", "SessionStart"])
    let ours: JSONValue = ["hooks": [["type": "command", "command": .string(w.ours), "timeout": 5]]]
    let want: JSONValue = [
      "hooks": [
        "SessionStart": [["matcher": "^(startup|resume)$", "hooks": [cmd("FAKE-restore.sh")]], groups[1], groups[2], w.startGroup],
        "SessionEnd": [["hooks": [cmd(w.start)]], ours],
        "PreCompact": [ours],
      ]
    ]
    #expect(try w.json() == want, "a session-start command under SessionEnd is not ours there either")
    #expect(await w.run("status")["hooks"]?["installed"] == true)
    // Twice in groups of their own: one stays (in place), the other goes with its emptied group.
    try w.write(["hooks": ["SessionEnd": [ours], "PreCompact": [ours], "SessionStart": [groups[2], w.startGroup, w.startGroup]]])
    let dup = await w.run("status")
    #expect(dup["hooks"]?["events"] == ["SessionEnd": "installed", "PreCompact": "installed", "SessionStart": "installed"])
    #expect(dup["hooks"]?["installed"] == false, "a duplicate is something install changes")
    #expect(await w.act("install")["changed"] == ["SessionStart"])
    #expect(try w.json() == ["hooks": ["SessionEnd": [ours], "PreCompact": [ours], "SessionStart": [groups[2], w.startGroup]]])
    // remove: ours only.
    #expect(await w.act("remove")["changed"] == ["SessionEnd", "PreCompact", "SessionStart"])
    #expect(try w.json() == ["hooks": ["SessionStart": [groups[2]]]])
  }

  @Test("SessionStart: ours pointing at a missing or another binary is reported and repointed in place")
  func repointed() async throws {
    let w = try HooksWorld()
    defer { w.remove() }
    let gone = HookCommand.command(.sessionStart, binary: "/Volumes/Old/SlackMe.app/Contents/MacOS/slackme-guard", dataRoot: w.data) + " || true"
    try w.write(["hooks": ["SessionStart": [["hooks": [cmd("FAKE-rex-hook")]], ["hooks": [cmd(gone)]]]]])
    #expect(await w.run("status")["hooks"]?["events"]?["SessionStart"] == "missing-binary")
    #expect(await w.act("install")["ok"] == true)
    #expect(try w.json()["hooks"]?["SessionStart"] == [["hooks": [cmd("FAKE-rex-hook")]], ["hooks": [["type": "command", "command": .string(w.start), "timeout": 5]]]])
    let elsewhere = JSPath.join(w.base, "Other.app", "Contents", "MacOS", "slackme-guard")
    try FS.mkdirp(JSPath.dirname(elsewhere))
    try FS.writeFile(elsewhere, "#!/bin/sh\n", mode: 0o755)
    try w.write(["hooks": ["SessionStart": [["hooks": [cmd(HookCommand.command(.sessionStart, binary: elsewhere, dataRoot: w.data) + " || true")]]]]])
    #expect(await w.run("status")["hooks"]?["events"]?["SessionStart"] == "other-binary")
    #expect(await w.act("install")["changed"] == ["SessionEnd", "PreCompact", "SessionStart"])
    #expect(try w.json()["hooks"]?["SessionStart"] == [w.startGroup])
  }

  @Test("the reply: session-event's command/timeout/entry as before, plus startCommand/startTimeout/startEntry (the Kit's spec, || true, parses back)")
  func replyShape() async throws {
    let w = try HooksWorld()
    defer { w.remove() }
    let h = try #require(await w.run("status")["hooks"]?.objectValue)
    #expect(h.keys == ["installed", "events", "old", "binary", "binaryExists", "command", "timeout", "entry", "startCommand", "startTimeout", "startEntry", "file"])
    let event = HookSpec(event: "SessionEnd", matcher: "", command: w.ours, timeout: HookCommand.sessionEventTimeout, onFailure: nil)
    #expect(h["command"]?.stringValue == w.ours && h["timeout"] == 5)
    #expect(h["entry"] == (try JSONParser.parse(HookCommand.settingsJSON([event])))["hooks"]?["SessionEnd"]?[0])
    let start = HookSpec(event: "SessionStart", matcher: "", command: w.start, timeout: HookCommand.sessionStartTimeout, onFailure: nil)
    #expect(h["startCommand"]?.stringValue == w.start && w.start.hasSuffix(" || true") && h["startTimeout"] == 5 && HookCommand.sessionStartTimeout == 5)
    #expect(h["startEntry"] == (try JSONParser.parse(HookCommand.settingsJSON([start])))["hooks"]?["SessionStart"]?[0])
    #expect(h["startEntry"] == w.startGroup, "no matcher, timeout 5")
    let parsed = try #require(HookCommand.parse(w.start))
    #expect(parsed == HookCommand.Parsed(binary: w.guardBinary, sub: .sessionStart, dataRoot: w.data, args: []))
    #expect(HookCommand.Sub(rawValue: "session-start") == .sessionStart && HookCommand.Sub.allCases.contains(.sessionStart))
  }
}
