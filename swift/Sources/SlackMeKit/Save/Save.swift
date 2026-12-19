// The app-save protocol (scripts/app-save.ts) for `slackme-save`: the ONLY writer for the app's editor and settings
// page. ONE JSON request on stdin → ONE JSON line on stdout, never echoing file text, private terms or secrets.
//
//   {"kind":"config","mode":"patch"|"replace",…}  {"kind":"doc",…}  {"kind":"init",…}  {"kind":"secret",…}
//   {"kind":"claude-hooks","action":"status"|"install"|"remove","baseSha":"…"}   (Swift only, plan §11.G)
//
// Replies and file writes are byte-identical to the TS script (vectors: save-ops.jsonl), with the Swift-only rules the
// plan adds: ConfigRisk (backends and mcpServers ·실행·, importers and sessionMemory ·비공개 자료· are risky too), the strict Swift-only
// config blocks, and the claude-hooks op. A pack's parts come from SavePackSource (LocalPack's, natively: mcpServers is
// risky, its secretEnv files are known secrets); TS loaded the pack in-process.

import Darwin
import Foundation

/// What saving needs from an installed pack: its parts (read-only and risky paths, secret file envs) and its own check of
/// a config file (TS: loadConfig ran the pack's checkConfig). slackme-save asks LocalPackSaveSource (no own check: the
/// mcpServers rules are the config loader's).
public protocol SavePackSource: Sendable {
  /// describe for `configFile`: the pack's parts and its check of that file (`problem` nil: it passed).
  func describe(configFile: String) async throws -> (info: PackDescription, problem: SaveConfigProblem?)
}

/// A config the loader refused, as loadConfig threw it: the message and, for a ZodError, its issues.
public struct SaveConfigProblem: Sendable, Equatable {
  public var message: String
  public var issues: [ConfigIssue]?
  public init(message: String, issues: [ConfigIssue]? = nil) {
    self.message = message
    self.issues = issues
  }

  /// "path: message; …" for a ZodError, else the message (app-save's error line, before its slice).
  public var summary: String {
    guard let issues else { return message }
    return issues.map { "\($0.pathString): \($0.message)" }.joined(separator: "; ")
  }

  /// app-save's config-op text: the issues (first 400) or the message (first 200).
  public var saveText: String { issues == nil ? jsSlice(message, 0, 200) : jsSlice(summary, 0, 400) }
}

public enum Save {
  /// Everything one save reads besides the request.
  public struct Context: Sendable {
    public var paths: Paths
    /// The process environment + .env (knownSecrets, PRIVATE_TERMS), as config.ts left process.env.
    public var env: BotEnv
    /// os.homedir(): "~/…" profile files and ~/.claude/settings.json.
    public var home: String
    /// os.tmpdir(): init's scratch config for the pack's check.
    public var tmpDir: String
    /// process.pid: tmp and backup names.
    public var pid: Int32
    public var clock: any Clock
    /// The installed pack (nil: none).
    public var pack: (any SavePackSource)?
    /// slackme-guard beside this executable: the claude-hooks command.
    public var guardBinary: String

    public init(
      paths: Paths, env: BotEnv, home: String, tmpDir: String = NSTemporaryDirectory(), pid: Int32 = getpid(),
      clock: any Clock = SystemClock(), pack: (any SavePackSource)? = nil, guardBinary: String
    ) {
      self.paths = paths
      self.env = env
      self.home = home
      self.tmpDir = tmpDir
      self.pid = pid
      self.clock = clock
      self.pack = pack
      self.guardBinary = guardBinary
    }

    var edits: String { JSPath.join(paths.stateDir, "edits") }
  }

  /// One request (stdin's bytes) → the reply line (no newline). Never throws.
  public static func handle(_ input: [UInt8], _ ctx: Context) async -> String {
    // app-save.ts's imports (review.ts, outbox.ts) open their JsonStores at load: STATE_DIR exists (0700) after any run.
    try? FS.mkdirp(ctx.paths.stateDir, mode: 0o700)
    let op: JSONValue
    do {
      op = try JSONParser.parse(String(decoding: input, as: UTF8.self))
    } catch {
      // Never echo a parse error: it quotes the input, and the input may be a token.
      return JSONWriter.stringify(.object(["ok": false, "error": "요청을 읽지 못했어요"]))
    }
    var out: JSObject
    do {
      out = try await withLock(ctx) { try await dispatch(op, ctx) }
    } catch is Busy {
      out = ["ok": false, "error": "다른 저장이 진행 중"]
    } catch {
      out = ["ok": false, "error": .string("실패: \(jsSlice(jsMessage(error), 0, 200))")]
    }
    return JSONWriter.stringify(.object(out))
  }

  static func dispatch(_ op: JSONValue, _ ctx: Context) async throws -> JSObject {
    guard case let .object(o) = op else {
      if op.isNull { throw JSThrown.type("Cannot read properties of null (reading 'kind')") }
      return ["ok": false, "error": "알 수 없는 요청"]
    }
    switch o["kind"] {
    case .string("config"): return try await saveConfig(o, ctx)
    case .string("doc"): return try await saveDoc(o, ctx)
    case .string("init"): return try await initInstall(o, ctx)
    case .string("secret"): return try saveSecret(o, ctx)
    case .string("claude-hooks"): return try ClaudeHooks.handle(o, ctx)
    case .string("doc-import"): return try await importDoc(o, ctx)
    case .string("doc-delete"): return try deleteDoc(o, ctx)
    case .string("doc-import-link"): return try await importLink(o, ctx)
    case .string("risky"): return try await riskyTable(ctx)
    default: return ["ok": false, "error": "알 수 없는 요청"]
    }
  }

  // MARK: - Lock, backups, atomic writes

  struct Busy: Error {}

  /// One saver at a time (the app may be clicked twice): state/edits/.lock, stale after a minute.
  static func withLock<T>(_ ctx: Context, _ fn: () async throws -> T) async throws -> T {
    try FS.mkdirp(ctx.edits, mode: 0o700)
    let lock = JSPath.join(ctx.edits, ".lock")
    if FS.exists(lock) {
      guard let st = try? FS.stat(lock) else { throw Busy() }
      if Double(ctx.clock.nowMs()) - st.mtimeMs > 60_000 { FS.rm(lock) }
    }
    let fd = open(lock, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Busy() }
    close(fd)
    defer { FS.rm(lock) }
    return try await fn()
  }

  /// The previous bytes → state/edits/<name>-<ts>-<pid>.bak (0600), the newest 30 per name kept.
  static func backup(_ name: String, _ bytes: [UInt8], _ ctx: Context) throws {
    try FS.mkdirp(ctx.edits, mode: 0o700)
    let ts = isoStamp(ctx.clock.nowMs())
    try FS.writeFile(JSPath.join(ctx.edits, "\(name)-\(ts)-\(ctx.pid).bak"), bytes, mode: 0o600)
    let mine = try FS.readdir(ctx.edits).filter { jsStartsWith($0, "\(name)-") && jsEndsWith($0, ".bak") }.jsSorted()
    for f in mine.prefix(max(0, mine.count - 30)) { FS.rm(JSPath.join(ctx.edits, f)) }
  }

  /// `new Date(ms).toISOString().replace(/[-:]/g, "").replace(/\..+/, "")`: 20261215T104500.
  static func isoStamp(_ ms: Int) -> String {
    let iso = jsISOString(ms).filter { $0 != "-" && $0 != ":" }
    return iso.split(separator: ".", maxSplits: 1).first.map(String.init) ?? iso
  }

  /// Written beside the target, the mode set, then renamed over it.
  static func writeAtomic(_ file: String, _ bytes: [UInt8], mode: mode_t, _ ctx: Context) throws {
    let tmp = "\(file).app-save.\(ctx.pid).tmp"
    try FS.writeFile(tmp, bytes, mode: mode)
    if chmod(tmp, mode) != 0 { throw FS.failure(errno, "chmod", tmp) }
    try FS.rename(tmp, file)
  }

  // MARK: - Small JS helpers

  static func sha(_ bytes: [UInt8]) -> String { sha256Hex(bytes: bytes) }

  /// JSON.parse (JSCompat's JSONParser words V8's four whole-input names, "undefined" etc., itself).
  static func parseJSON(_ s: String) throws -> JSONValue { try JSONParser.parse(s) }

  /// `x !== op.baseSha` the other way round: only the same string matches.
  static func matches(_ sha: String, _ base: JSONValue?) -> Bool {
    if case let .string(s)? = base { return jsStrictEquals(s, sha) }
    return false
  }

  /// `String(x ?? "")`.
  static func str(_ v: JSONValue?) -> String {
    switch v {
    case nil, .null?: return ""
    default: return jsToString(v)
    }
  }

  /// `p.join(".")`: null elements become "".
  static func joinPath(_ keys: [JSONValue]) -> String {
    keys.map { $0.isNull ? "" : jsToString($0) }.joined(separator: ".")
  }

  /// `JSON.stringify(a) === JSON.stringify(b)` (undefined stringifies to undefined).
  static func same(_ a: JSONValue?, _ b: JSONValue?) -> Bool {
    switch (a, b) {
    case (nil, nil): return true
    case let (x?, y?): return jsStrictEquals(JSONWriter.stringify(x), JSONWriter.stringify(y))
    default: return false
    }
  }

  /// A canonical array index ("0", "17"; never "01" or "-1"), as JS property keys name array elements.
  static func arrayIndex(_ k: String) -> Int? {
    guard !k.isEmpty, k.utf8.count <= 10, k.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
    guard k == "0" || k.utf8.first != 48, let n = Int(k), n < 4_294_967_295 else { return nil }
    return n
  }

  static let objectProtoNames: Set<String> = [
    "__defineGetter__", "__defineSetter__", "__lookupGetter__", "__lookupSetter__", "hasOwnProperty", "isPrototypeOf",
    "propertyIsEnumerable", "toLocaleString", "toString", "valueOf",
  ]
  static let arrayProtoNames: Set<String> = [
    "at", "concat", "copyWithin", "entries", "every", "fill", "filter", "find", "findIndex", "findLast", "findLastIndex",
    "flat", "flatMap", "forEach", "includes", "indexOf", "join", "keys", "lastIndexOf", "map", "pop", "push", "reduce",
    "reduceRight", "reverse", "shift", "slice", "some", "sort", "splice", "toLocaleString", "toReversed", "toSorted",
    "toSpliced", "toString", "unshift", "values", "with",
  ]
  static let stringProtoNames: Set<String> = [
    "anchor", "at", "big", "blink", "bold", "charAt", "charCodeAt", "codePointAt", "concat", "endsWith", "fixed",
    "fontcolor", "fontsize", "includes", "indexOf", "isWellFormed", "italics", "lastIndexOf", "link", "localeCompare",
    "match", "matchAll", "normalize", "padEnd", "padStart", "repeat", "replace", "replaceAll", "search", "slice", "small",
    "split", "startsWith", "strike", "sub", "substr", "substring", "sup", "toLocaleLowerCase", "toLocaleUpperCase",
    "toLowerCase", "toString", "toUpperCase", "toWellFormed", "trim", "trimEnd", "trimLeft", "trimRight", "trimStart",
    "valueOf",
  ]

  /// Arrays the patch walk would grow past this many elements: JSON.stringify gives up on them in TS.
  static let maxArray = 10_000_000
}

/// A JS exception with V8's text (TypeError, RangeError, Error), for the replies that quote `(e as Error).message`.
struct JSThrown: JSErrorConvertible, CustomStringConvertible {
  var name: String
  var message: String
  var jsName: String { name }
  var jsMessage: String { message }
  var description: String { message }
  static func type(_ m: String) -> JSThrown { JSThrown(name: "TypeError", message: m) }
  static func range(_ m: String) -> JSThrown { JSThrown(name: "RangeError", message: m) }
  static func error(_ m: String) -> JSThrown { JSThrown(name: "Error", message: m) }
}
