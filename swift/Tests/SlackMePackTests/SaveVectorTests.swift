// scripts/app-save.ts ↔ SlackMeKit/Save, byte for byte: every save-ops vector (scripts/parity/save-ops.ts ran the real
// TS script on a scratch data root) is replayed in-process on a scratch data root laid out the same way, and the reply
// line, every file and folder it left (text and mode), what it wrote under HOME and its backups must match.
import Darwin
import Foundation
import SlackMeTesting
import Testing

@Suite("app-save vectors")
struct SaveVectorTests {
  @Test("save-ops: every TS app-save case gives the same reply and leaves the same files")
  func vectors() async throws {
    let all = try Vectors.load("save-ops")
    #expect(all.count >= 70)
    let modes = umask(0o022)
    umask(modes)  // modes are compared only under the umask the vectors were made with
    for v in all {
      let mismatch = try await replay(v, compareModes: modes == 0o022)
      #expect(mismatch == nil, "\(v.location) \(v["name"]?.stringValue ?? ""): \(mismatch ?? "")")
    }
  }

  /// One case: nil when Swift did exactly what TS did, else what differed.
  func replay(_ v: Vector, compareModes: Bool) async throws -> String? {
    let dir = try TempDataRoot.makeTempDir("slackme-save-vec-")
    defer { FS.rm(dir, recursive: true) }
    let data = JSPath.join(dir, v["data"]?.stringValue ?? "data")
    let home = JSPath.join(dir, "home")
    try FS.mkdirp(home)
    let files = v["files"]?.objectValue ?? JSObject()
    if !files.isEmpty || v["data"] == "data" { try FS.mkdirp(data) }
    func fill(_ s: String) -> String { jsSplit(jsSplit(s, "{data}").joined(separator: data), "{home}").joined(separator: home) }
    for (rel, f) in files {
      let p = JSPath.join(data, rel)
      try FS.mkdirp(JSPath.dirname(p))
      try FS.writeFile(p, fill(f["text"]?.stringValue ?? ""))
      chmod(p, mode_t(f["mode"]?.numberValue ?? 0o644))
    }
    if let lock = v["lock"]?.stringValue {
      let p = JSPath.join(data, "state", "edits", ".lock")
      try FS.mkdirp(JSPath.dirname(p), mode: 0o700)
      try FS.writeFile(p, "", mode: 0o600)
      if lock == "stale" {
        let t = timespec(tv_sec: time(nil) - 120, tv_nsec: 0)
        var times = [t, t]
        _ = utimensat(AT_FDCWD, p, &times, 0)
      }
    }
    let request: String
    if let raw = v["raw"]?.stringValue {
      request = raw
    } else {
      let shaRe = JSRegex(#"\{sha:([^}]*)\}"#, "g")
      request = shaRe.replace(fill(JSONWriter.stringify(v["op"] ?? .null))) { m in
        let rel = m[1] ?? ""
        return rel.isEmpty ? sha256Hex("") : ((try? FS.readFile(JSPath.join(data, rel))).map { sha256Hex(bytes: $0) } ?? "")
      }
    }
    var base = ["PATH": "/usr/bin:/bin", "HOME": home, "TZ": "UTC", "LANG": "en_US.UTF-8", "SLACKME_DATA_ROOT": data]
    for (k, x) in v["env"]?.objectValue ?? JSObject() { base[k] = x.stringValue ?? "" }
    let paths = Paths(codeRoot: TestRepo.root, dataRoot: data)
    let ctx = Save.Context(paths: paths, env: BotEnv.load(paths: paths, base: base), home: home, guardBinary: JSPath.join(home, "no-guard"))
    let line = await Save.handle(Array(request.utf8), ctx)
    func norm(_ s: String) -> String { jsSplit(jsSplit(s, data).joined(separator: "{data}"), home).joined(separator: "{home}") }

    let want = v.output
    if !jsStrictEquals(norm(line + "\n"), want["reply"]?.stringValue ?? "") {
      return "reply\n  swift: \(norm(line))\n  ts:    \(want["reply"]?.stringValue ?? "")"
    }
    for (key, root) in [("files", data), ("home", home)] {
      let got = listing(root, norm)
      let exp = want[key]?.arrayValue ?? []
      if got.count != exp.count || zip(got, exp).contains(where: { !same($0, $1, compareModes) }) {
        return "\(key)\n  swift: \(JSONWriter.stringify(.array(got)))\n  ts:    \(JSONWriter.stringify(.array(exp)))"
      }
    }
    let gotBackups = backups(data)
    let expBackups = want["backups"]?.arrayValue ?? []
    if gotBackups.count != expBackups.count || zip(gotBackups, expBackups).contains(where: { !same($0, $1, compareModes) }) {
      return "backups\n  swift: \(JSONWriter.stringify(.array(gotBackups)))\n  ts:    \(JSONWriter.stringify(.array(expBackups)))"
    }
    return nil
  }

  func same(_ a: JSONValue, _ b: JSONValue, _ modes: Bool) -> Bool {
    guard case var .object(x) = a, case var .object(y) = b else { return a == b }
    if !modes {
      _ = x.removeValue(forKey: "mode")
      _ = y.removeValue(forKey: "mode")
    }
    return Vectors.same(.object(x), .object(y))
  }

  /// The exporter's listing: folders and files under `dir`, sorted by name at each level, the lock and backups left out.
  func listing(_ dir: String, _ norm: (String) -> String) -> [JSONValue] {
    var out: [JSONValue] = []
    func walk(_ d: String, _ rel: String) {
      for name in ((try? FS.readdir(d)) ?? []).jsSorted() {
        let r = rel.isEmpty ? name : "\(rel)/\(name)"
        let p = JSPath.join(d, name)
        var st = Darwin.stat()
        guard lstat(p, &st) == 0 else { continue }
        let mode = JSONValue.string(String(st.st_mode & 0o777, radix: 8))
        if (st.st_mode & S_IFMT) == S_IFDIR {
          out.append(["path": .string(r), "dir": true, "mode": mode])
          walk(p, r)
        } else if !(r.hasPrefix("state/edits/") && (name == ".lock" || name.hasSuffix(".bak"))) {
          out.append(["path": .string(r), "mode": mode, "text": .string(norm((try? FS.readText(p)) ?? ""))])
        }
      }
    }
    if FS.exists(dir) { walk(dir, "") }
    return out
  }

  func backups(_ data: String) -> [JSONValue] {
    let edits = JSPath.join(data, "state", "edits")
    let stamp = JSRegex(#"-\d{8}T\d{6}-\d+\.bak$"#)
    return ((try? FS.readdir(edits)) ?? []).filter { $0.hasSuffix(".bak") }.jsSorted().map { f in
      let p = JSPath.join(edits, f)
      let mode = (try? FS.stat(p)).map { String($0.mode & 0o777, radix: 8) } ?? ""
      return ["name": .string(stamp.replace(f, with: "")), "mode": .string(mode), "text": .string((try? FS.readText(p)) ?? "")]
    }
  }
}
