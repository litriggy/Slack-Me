// The global Claude Code hooks (plan §11.B/G; SessionStart: private/knowledge-hub §3.3), as a save op the app runs
// after showing the exact entries and asking:
//   {"kind":"claude-hooks","action":"status"|"install"|"remove","baseSha":"<sha256 of settings.json as status read it>"}
// It touches only its own three entries, one per event, each a command hook with timeout 5 and no matcher:
// SessionEnd and PreCompact run `'<slackme-guard>' session-event --data-root '<root>' || true` (queues the session),
// SessionStart runs `'<slackme-guard>' session-start --data-root '<root>' || true` (the knowledge folder's pointer).
// install replaces the old jq entry that wrote the same queue (found by its queue path; SessionEnd and PreCompact only)
// in place when its group has no matcher; from a group with a matcher (an old PreCompact "auto" would limit ours to
// some events) the entry is taken out and ours goes into a group of its own at the end, as a missing entry does (so
// ours never joins another tool's group: SessionStart usually holds some already); status never calls an entry under a
// matcher installed. remove takes ours (and that old entry) out again, dropping only the groups and lists it emptied.
// Other hooks, env and every other key stay as they are, in their order. Before a write: the base sha again, a backup
// in state/edits/claude-settings-<ts>-<pid>.bak, then tmp + rename keeping the file's mode (through a symlink, onto its
// target). Replies carry states, our own commands and shas only, never the file's contents. The file is
// <home>/.claude/settings.json (tests: a fixture HOME).

import Darwin

extension Save {
  enum ClaudeHooks {
    /// In reply order: the two that queue the session (session-event), then the knowledge folder's pointer.
    static let events = ["SessionEnd", "PreCompact", startEvent]
    /// The event whose entry runs session-start.
    static let startEvent = "SessionStart"
    static let shownFile = "~/.claude/settings.json"

    static func handle(_ op: JSObject, _ ctx: Context) throws -> JSObject {
      let action = op["action"]?.stringValue ?? ""
      guard ["status", "install", "remove"].contains(action) else { return ["ok": false, "error": "알 수 없는 요청"] }
      let file = JSPath.join(ctx.home, ".claude", "settings.json")
      let exists = FS.exists(file)
      let raw: [UInt8] = exists ? try FS.readFile(file) : []
      let rawSha = sha(raw)
      guard var root = settings(raw) else {
        return ["ok": false, "error": .string("\(shownFile)을 JSON으로 읽지 못했어요 · 파일을 직접 확인해 주세요")]
      }
      if action == "status" { return ["ok": true, "sha": .string(rawSha), "hooks": status(root, ctx)] }
      if !matches(rawSha, op["baseSha"]) {
        return ["ok": false, "conflict": true, "currentSha": .string(rawSha), "error": "다른 곳에서 바뀜 · 다시 불러오기"]
      }
      var hooks: JSObject
      switch root["hooks"] {
      case nil: hooks = JSObject()
      case let .object(o)?: hooks = o
      default: return shapeError
      }
      let hadHooks = root["hooks"] != nil
      var changed: [String] = []
      if action == "install" {
        guard isExecutable(ctx.guardBinary) else {
          return ["ok": false, "error": .string("slackme-guard를 찾지 못했어요 (\(shortPath(ctx.guardBinary, ctx))) · 앱을 다시 설치해 주세요")]
        }
        for e in events {
          var groups: [JSONValue]
          switch hooks[e] {
          case nil: groups = []
          case let .array(a)?: groups = a
          default: return shapeError
          }
          let before = groups
          install(&groups, e, ctx)
          if groups != before {
            hooks[e] = .array(groups)
            changed.append(e)
          }
        }
        if !changed.isEmpty { root["hooks"] = .object(hooks) }
      } else {
        for e in events {
          guard let v = hooks[e] else { continue }
          guard case var .array(groups) = v else { return shapeError }
          let before = groups
          remove(&groups, e, ctx)
          guard groups != before else { continue }
          changed.append(e)
          if groups.isEmpty { _ = hooks.removeValue(forKey: e) } else { hooks[e] = .array(groups) }
        }
        if !changed.isEmpty {
          if hooks.isEmpty && hadHooks { _ = root.removeValue(forKey: "hooks") } else { root["hooks"] = .object(hooks) }
        }
      }
      if changed.isEmpty { return ["ok": true, "sha": .string(rawSha), "changed": [], "hooks": status(root, ctx)] }

      let now: [UInt8] = FS.exists(file) ? try FS.readFile(file) : []
      if !matches(sha(now), op["baseSha"]) { return ["ok": false, "conflict": true, "error": "저장 직전에 바뀜"] }
      if exists { try backup("claude-settings", raw, ctx) } else { try FS.mkdirp(JSPath.dirname(file), mode: 0o700) }
      // A symlinked settings.json (a dotfiles repo) keeps its link: the target is what gets rewritten.
      let target = exists ? (realPath(file) ?? file) : file
      let text = JSONWriter.stringify(.object(root), indent: 2) + (exists && raw.last != 0x0A ? "" : "\n")
      try writeAtomic(target, Array(text.utf8), mode: exists ? try FS.stat(target).mode & 0o777 : 0o600, ctx)
      return ["ok": true, "sha": .string(sha256Hex(text)), "changed": .array(changed.map { .string($0) }), "hooks": status(root, ctx)]
    }

    static let shapeError: JSObject = ["ok": false, "error": "~/.claude/settings.json의 hooks 형식이 예상과 달라요 · 직접 확인해 주세요"]

    /// The file as an object ({} when missing or blank); nil when it is not a JSON object.
    static func settings(_ raw: [UInt8]) -> JSObject? {
      let text = String(decoding: raw, as: UTF8.self)
      if jsTrim(text).isEmpty { return JSObject() }
      guard let v = try? JSONParser.parse(text), case let .object(o) = v else { return nil }
      return o
    }

    /// Our session-event command for this data root (SessionEnd, PreCompact).
    static func command(_ ctx: Context) -> String { HookCommand.sessionEvent(binary: ctx.guardBinary, dataRoot: ctx.paths.dataRoot) }

    /// Our session-start command for this data root (SessionStart). ` || true` as session-event: a moved or broken
    /// binary must not show up as a hook error in every session.
    static func startCommand(_ ctx: Context) -> String {
      HookCommand.command(.sessionStart, binary: ctx.guardBinary, dataRoot: ctx.paths.dataRoot) + " || true"
    }

    /// One event's entry exactly as the Kit builds settings (`{"hooks":[{"type","command","timeout"}]}`, no matcher).
    static func entry(_ event: String, _ ctx: Context) -> JSONValue {
      let spec =
        event == startEvent
        ? HookSpec(event: event, matcher: "", command: startCommand(ctx), timeout: HookCommand.sessionStartTimeout, onFailure: nil)
        : HookSpec(event: event, matcher: "", command: command(ctx), timeout: HookCommand.sessionEventTimeout, onFailure: nil)
      let json = try? JSONParser.parse(HookCommand.settingsJSON([spec]))
      return json?["hooks"]?[event]?.arrayValue?.first ?? .null
    }

    static func hookObject(_ event: String, _ ctx: Context) -> JSONValue { entry(event, ctx)["hooks"]?.arrayValue?.first ?? .null }

    enum Found: Equatable {
      /// Ours (this event's sub for this data root), with the binary it runs.
      case ours(String)
      /// The jq line that appended to this data root's queue before slackme-guard did.
      case old
    }

    /// By parsing only (another tool's SessionStart command may well contain "session-start"): ours is this event's sub
    /// for this data root. The jq line only ever queued sessions, so SessionStart has no old entry.
    static func classify(_ command: String, _ event: String, _ ctx: Context) -> Found? {
      let sub: HookCommand.Sub = event == startEvent ? .sessionStart : .sessionEvent
      if let p = HookCommand.parse(command), p.sub == sub, let root = p.dataRoot, samePath(root, ctx.paths.dataRoot) {
        return .ours(p.binary)
      }
      return event != startEvent && queuePaths(ctx).contains { jsIncludes(command, $0) } ? .old : nil
    }

    /// The queue path as a hand-written hook may spell it: absolute, from ~ or $HOME, with escaped spaces.
    static func queuePaths(_ ctx: Context) -> [String] {
      var out: [String] = []
      for q in [ctx.paths.claudeSessionsQueue, JSPath.join(ctx.paths.dataRoot, "state", "claude-sessions.queue")] {
        var forms = [q]
        if jsStartsWith(q, ctx.home + "/") {
          let rest = jsSlice(q, jsLength(ctx.home))
          forms += ["~" + rest, "$HOME" + rest, "${HOME}" + rest]
        }
        for f in forms + forms.map({ jsSplit($0, " ").joined(separator: "\\ ") }) where !out.contains(f) { out.append(f) }
      }
      return out
    }

    /// Every hook command in one event's groups, with its place and whether its group has a matcher (any non-empty
    /// one: it limits the hook to some events).
    static func found(_ groups: [JSONValue], _ event: String, _ ctx: Context) -> [(group: Int, hook: Int, what: Found, matched: Bool)] {
      var out: [(Int, Int, Found, Bool)] = []
      for (gi, g) in groups.enumerated() {
        guard case let .array(hs)? = g.objectValue?["hooks"] else { continue }
        let matched: Bool
        switch g.objectValue?["matcher"] {
        case nil, .null?: matched = false
        case let .string(m)?: matched = !m.isEmpty
        default: matched = true  // an odd matcher value: ours does not belong under it either
        }
        for (hi, h) in hs.enumerated() {
          guard let cmd = h.objectValue?["command"]?.stringValue, let what = classify(cmd, event, ctx) else { continue }
          out.append((gi, hi, what, matched))
        }
      }
      return out
    }

    /// Ours in place of the first entry (ours or the old one) in a group without a matcher (the group keeps its other
    /// hooks), every further one removed; when there is none such, all of them go and ours is a new group at the end.
    static func install(_ groups: inout [JSONValue], _ event: String, _ ctx: Context) {
      let hits = found(groups, event, ctx)
      guard let first = hits.first(where: { !$0.matched }) else {
        removeHits(&groups, hits)
        groups.append(entry(event, ctx))
        return
      }
      update(&groups, first.group) { $0[first.hook] = hookObject(event, ctx) }
      removeHits(&groups, hits.filter { !($0.group == first.group && $0.hook == first.hook) })
    }

    /// Ours and the old entry out; groups emptied by that go too.
    static func remove(_ groups: inout [JSONValue], _ event: String, _ ctx: Context) {
      removeHits(&groups, found(groups, event, ctx))
    }

    private static func update(_ groups: inout [JSONValue], _ g: Int, _ edit: (inout [JSONValue]) -> Void) {
      guard case var .object(o) = groups[g], case var .array(hs)? = o["hooks"] else { return }
      edit(&hs)
      o["hooks"] = .array(hs)
      groups[g] = .object(o)
    }

    private static func removeHits(_ groups: inout [JSONValue], _ hits: [(group: Int, hook: Int, what: Found, matched: Bool)]) {
      for g in Set(hits.map(\.group)).sorted(by: >) {
        let drop = Set(hits.filter { $0.group == g }.map(\.hook))
        var emptied = false
        update(&groups, g) { hs in
          hs = hs.enumerated().filter { !drop.contains($0.offset) }.map(\.element)
          emptied = hs.isEmpty
        }
        if emptied { groups.remove(at: g) }
      }
    }

    /// What the app shows: per event "installed" | "other-binary" | "missing-binary" | "old" | "none", our exact
    /// entries and commands (command/timeout/entry: session-event's; startCommand/startTimeout/startEntry:
    /// session-start's), and whether install would change anything (installed: all three ours, nothing to move).
    static func status(_ root: JSObject, _ ctx: Context) -> JSONValue {
      var states = JSObject()
      var all = true
      var old = 0
      var extra = false
      let hooks = root["hooks"]?.objectValue
      for e in events {
        let hits = found(hooks?[e]?.arrayValue ?? [], e, ctx)
        var ours: [String] = []
        for h in hits {
          // Ours under a matcher runs for some events only: like the old entry, install still has to move it.
          if case let .ours(bin) = h.what, !h.matched { ours.append(bin) } else { old += 1 }
        }
        extra = extra || hits.count > 1
        let state: String
        if ours.contains(where: { samePath($0, ctx.guardBinary) && isExecutable($0) }) {
          state = "installed"
        } else if ours.contains(where: isExecutable) {
          state = "other-binary"
        } else if !ours.isEmpty {
          state = "missing-binary"
        } else if !hits.isEmpty {
          state = "old"
        } else {
          state = "none"
        }
        if state != "installed" { all = false }
        states[e] = .string(state)
      }
      var h = JSObject()
      h["installed"] = .bool(all && old == 0 && !extra)
      h["events"] = .object(states)
      h["old"] = .number(Double(old))
      h["binary"] = .string(ctx.guardBinary)
      h["binaryExists"] = .bool(isExecutable(ctx.guardBinary))
      h["command"] = .string(command(ctx))
      h["timeout"] = .number(Double(HookCommand.sessionEventTimeout))
      h["entry"] = entry(events[0], ctx)
      h["startCommand"] = .string(startCommand(ctx))
      h["startTimeout"] = .number(Double(HookCommand.sessionStartTimeout))
      h["startEntry"] = entry(startEvent, ctx)
      h["file"] = .string(shownFile)
      if root["disableAllHooks"] == .bool(true) { h["warnings"] = ["disableAllHooks"] }
      return .object(h)
    }

    static func isExecutable(_ path: String) -> Bool {
      var st = Darwin.stat()
      return access(path, X_OK) == 0 && stat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    static func samePath(_ a: String, _ b: String) -> Bool {
      JSPath.resolve([a], cwd: "/") == JSPath.resolve([b], cwd: "/")
    }

    static func realPath(_ p: String) -> String? {
      guard let r = realpath(p, nil) else { return nil }
      defer { free(r) }
      return String(cString: r)
    }

    static func shortPath(_ p: String, _ ctx: Context) -> String {
      jsStartsWith(p, ctx.home + "/") ? "~" + jsSlice(p, jsLength(ctx.home)) : p
    }
  }
}
