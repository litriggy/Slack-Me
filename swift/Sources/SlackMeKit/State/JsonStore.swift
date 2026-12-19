import Foundation
import os

// state.ts: the small JSON file stores every state file goes through. Same files, same bytes as TS (rollback: the TS
// bot reads what these write): `JSON.stringify(v, null, 2)`, mode 600 on creation, tmp + rename, in the 700 state dir.

/// One JSON file in the state dir (state.ts JsonStore). A value over a file, no cache: `read()` reads it whole every
/// time; a missing or unparsable file reads as `fallback()`.
///
///     let store = JsonStore("reviews.json", dir: paths.stateDir) { ["jobs": []] }
///     try store.update { v in … }        // read, change in place, write back
public struct JsonStore: Sendable {
  public let dir: String
  public let file: String
  private let fallback: @Sendable () -> JSONValue

  /// Creates the directory (recursive, mode 700) like the TS constructor; a failure surfaces at the first write.
  public init(_ name: String, dir: String, fallback: @escaping @Sendable () -> JSONValue) {
    try? FS.mkdirp(dir, mode: 0o700)
    self.dir = dir
    file = JSPath.join(dir, name)
    self.fallback = fallback
  }

  /// `JSON.parse(readFileSync(file, "utf8"))`, else the fallback.
  public func read() -> JSONValue {
    guard let text = try? FS.readText(file), let v = try? JSONParser.parse(text) else { return fallback() }
    return v
  }

  /// `JSON.stringify(value, null, 2)` to `<file>.<pid>.tmp` (mode 600), renamed over the file. Throws Node's fs error.
  public func write(_ value: JSONValue) throws {
    try StateFile.locked(file) { try StateFile.writeAtomic(file, JSONWriter.stringify(value, indent: 2)) }
  }

  /// read → change → write (state.ts update); the value written. TS writes even when nothing changed: so does this.
  @discardableResult
  public func update(_ fn: (inout JSONValue) throws -> Void) throws -> JSONValue {
    try StateFile.locked(file) {
      var v = read()
      try fn(&v)
      try write(v)
      return v
    }
  }
}

/// Handled Slack message keys, so a duplicate delivery is ignored (state.ts SeenSet): state/seen.json, the last `cap`
/// keys in claim order. Loaded once; `claim` checks, records and writes under one lock.
public final class SeenSet: Sendable {
  public let store: JsonStore
  public let cap: Int
  private let members: OSAllocatedUnfairLock<Members>

  /// A JS Set read from the file: insertion order, strings compared by code units. Values that are not strings (a
  /// hand-edited file) are kept and written back as TS would, and never match a key.
  private struct Members: Sendable {
    var order: [JSONValue] = []
    var strings: Set<JSKey> = []

    mutating func add(_ v: JSONValue) {
      switch v {
      case let .string(s):
        if strings.insert(JSKey(s)).inserted { order.append(v) }
      case .array, .object:
        order.append(v)  // a Set holds distinct objects by reference
      default:
        if !order.contains(v) { order.append(v) }
      }
    }

    mutating func removeOldest(_ n: Int) {
      for v in order.prefix(n) { if case let .string(s) = v { strings.remove(JSKey(s)) } }
      order.removeFirst(n)
    }
  }

  public init(name: String = "seen.json", cap: Int = 5000, dir: String) {
    store = JsonStore(name, dir: dir) { [] }
    self.cap = cap
    var m = Members()
    // `new Set(store.read())`. TS throws on a non-iterable file; that file can only be a hand edit: start empty.
    for v in store.read().arrayValue ?? [] { m.add(v) }
    members = OSAllocatedUnfairLock(initialState: m)
  }

  /// True if the key was new (and records it); false for a duplicate. Throws when the file cannot be written; the key
  /// then stays claimed in memory, as in TS.
  public func claim(_ key: String) throws -> Bool {
    try members.withLock { m in
      if m.strings.contains(JSKey(key)) { return false }
      m.add(.string(key))
      if m.order.count > cap { m.removeOldest(m.order.count - cap) }
      try store.write(.array(m.order))
      return true
    }
  }
}

/// Write habits shared by the state files.
enum StateFile {
  /// `writeFileSync(<file>.<pid>.tmp, text, { mode: 0o600 })` then `renameSync` over the file (state.ts, health.ts,
  /// posted.ts compaction).
  static func writeAtomic(_ file: String, _ text: String) throws {
    let tmp = "\(file).\(getpid()).tmp"
    try FS.writeFile(tmp, text, mode: 0o600)
    try FS.rename(tmp, file)
  }

  private static let locks = OSAllocatedUnfairLock<[String: NSRecursiveLock]>(initialState: [:])

  /// Serialises one file's read-modify-write within this process. TS never ran two at once (one thread); here the
  /// outbox is sealed on the bot's actor while a poster consumes off it, and a shared `<pid>.tmp` must not be written
  /// twice at the same time. Recursive: a write inside an update of the same file goes through.
  static func locked<R>(_ file: String, _ body: () throws -> R) rethrows -> R {
    let lock = locks.withLock { table in
      if let l = table[file] { return l }
      let l = NSRecursiveLock()
      table[file] = l
      return l
    }
    lock.lock()
    defer { lock.unlock() }
    return try body()
  }
}
