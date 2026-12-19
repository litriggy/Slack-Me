// The knowledge folder's file operations. Every path is a relative path under a root, checked here (no "", ".", ".."
// or absolute parts); folders are created 0700 one component at a time, each existing one checked with lstat (a link
// on the way refuses, review M2); files are written 0600 through a temp file and a rename (a reader never sees half a
// file, and a link put where a file was is replaced, not followed). Only single files and links are ever removed —
// never through a link — and folders only when empty. Nothing here removes a tree in one call.
import Darwin
import Foundation
import SlackMeKit

enum HubFolder {
  /// Our temp files ("<dir>/.slackme-hub.<pid>.<random>.tmp"): a leftover of a killed pass is removed by the next one.
  static let tempPrefix = ".slackme-hub."

  struct Refused: Error, CustomStringConvertible {
    let description: String
  }

  /// What a file holds as far as the pass is concerned.
  enum Content: Equatable {
    case text(String)
    case missing
    /// A link, a folder or anything but a regular file.
    case notFile
    case tooLarge
    /// NUL bytes: not a text file (it cannot be checked).
    case notText
    case unreadable
  }

  /// The parts of a relative path, nil when it is not a plain one under the root.
  static func parts(_ rel: String) -> [String]? {
    guard !rel.isEmpty, !jsStartsWith(rel, "/"), !rel.contains("\u{0}") else { return nil }
    let p = jsSplit(rel, "/")
    guard p.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
    return p
  }

  static func lstat(_ path: String) -> Darwin.stat? {
    var st = Darwin.stat()
    return Darwin.lstat(path, &st) == 0 ? st : nil
  }

  static func isDir(_ st: Darwin.stat) -> Bool { (st.st_mode & S_IFMT) == S_IFDIR }
  static func isFile(_ st: Darwin.stat) -> Bool { (st.st_mode & S_IFMT) == S_IFREG }

  /// Review M2: creates the owner's folder from "/" down, one missing component at a time (0700); every existing
  /// component must be a real folder (lstat: a link or a file anywhere on the way refuses).
  static func makeRoot(_ root: String) throws {
    guard JSPath.isAbsolute(root), let p = parts(jsSlice(root, 1)) else { throw Refused(description: "경로가 올바르지 않아요") }
    _ = try ensureDir(root: "/", p)
  }

  /// The folder `dirParts` under `root`, created 0700 part by part; refused when a part is a link or a file.
  static func ensureDir(root: String, _ dirParts: [String]) throws -> String {
    var cur = root
    for part in dirParts {
      cur = JSPath.join(cur, part)
      if let st = lstat(cur) {
        guard isDir(st) else { throw Refused(description: "폴더 자리에 링크나 파일이 있어요") }
      } else if mkdir(cur, 0o700) != 0 {
        guard errno == EEXIST, let st = lstat(cur), isDir(st) else { throw FS.failure(errno, "mkdir", cur) }
      }
    }
    return cur
  }

  /// Reads a regular file (never through a link) of at most `cap` bytes as text.
  static func read(_ path: String, cap: Int) -> Content {
    guard let st = lstat(path) else { return .missing }
    guard isFile(st) else { return .notFile }
    if Int(st.st_size) > cap { return .tooLarge }
    guard let bytes = try? FS.readFile(path) else { return .unreadable }
    if bytes.count > cap { return .tooLarge }
    if bytes.contains(0) { return .notText }
    return .text(String(decoding: bytes, as: UTF8.self))
  }

  /// Writes `text` at `rel` (0600) unless it already holds exactly that; true when it wrote.
  @discardableResult
  static func write(root: String, rel: String, text: String) throws -> Bool {
    guard let p = parts(rel) else { throw Refused(description: "경로가 올바르지 않아요") }
    let dir = try ensureDir(root: root, Array(p.dropLast()))
    let path = JSPath.join(dir, p[p.count - 1])
    if let st = lstat(path) {
      if isDir(st) { throw Refused(description: "파일 자리에 폴더가 있어요") }
      if isFile(st), let cur = try? FS.readFile(path), cur == Array(text.utf8) { return false }
    }
    let tmp = JSPath.join(dir, "\(tempPrefix)\(getpid()).\(UInt64.random(in: 0...UInt64.max)).tmp")
    let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw FS.failure(errno, "open", tmp) }
    let bytes = Array(text.utf8)
    var off = 0
    var failure: Int32 = 0
    while off < bytes.count {
      let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + off, bytes.count - off) }
      if n < 0 {
        if errno == EINTR { continue }
        failure = errno
        break
      }
      off += n
    }
    close(fd)
    if failure != 0 {
      unlink(tmp)
      throw FS.failure(failure, "write", tmp)
    }
    if Darwin.rename(tmp, path) != 0 {
      let e = errno
      unlink(tmp)
      throw FS.failure(e, "rename", tmp, dest: path)
    }
    return true
  }

  /// Removes the single file (or link) at `rel`; a missing one is fine, a folder is refused.
  static func remove(root: String, rel: String) throws {
    guard parts(rel) != nil else { throw Refused(description: "경로가 올바르지 않아요") }
    let path = JSPath.join(root, rel)
    guard let st = lstat(path) else { return }
    if isDir(st) { throw Refused(description: "파일 자리에 폴더가 있어요") }
    if unlink(path) != 0 && errno != ENOENT { throw FS.failure(errno, "unlink", path) }
  }

  /// Removes the now-empty folders above each removed file, deepest first, never the root. A folder holding only
  /// Finder's .DS_Store counts as empty.
  static func pruneEmpty(root: String, removed: [String]) {
    var dirs = Set<String>()
    for rel in removed {
      guard var p = parts(rel) else { continue }
      p.removeLast()
      while !p.isEmpty {
        dirs.insert(p.joined(separator: "/"))
        p.removeLast()
      }
    }
    for d in dirs.sorted(by: { jsSplit($0, "/").count > jsSplit($1, "/").count }) {
      let path = JSPath.join(root, d)
      guard let st = lstat(path), isDir(st) else { continue }
      let names = (try? FS.readdir(path)) ?? ["?"]
      if names == [".DS_Store"] { unlink(JSPath.join(path, ".DS_Store")) }
      _ = rmdir(path)  // fails (and leaves it) when not empty
    }
  }

  /// Every regular file under the root (relative paths), never through a link; names only, nothing is read. Finder's
  /// files are left out; our own leftover temp files are removed (never inside a docs/ folder: D's alone). At most
  /// `limit` files, `maxDepth` folders deep (`cut`: the walk stopped early).
  static func walk(root: String, limit: Int = 2000, maxDepth: Int = 10) -> (files: [String], cut: Bool) {
    var out: [String] = []
    var cut = false
    func visit(_ rel: String, depth: Int) {
      let dir = rel.isEmpty ? root : JSPath.join(root, rel)
      guard let names = try? Knowledge.readdir(dir) else { return }
      for n in names {
        if out.count >= limit {
          cut = true
          return
        }
        if n == ".DS_Store" || jsStartsWith(n, "._") { continue }
        let r = rel.isEmpty ? n : "\(rel)/\(n)"
        let path = JSPath.join(root, r)
        guard let st = lstat(path) else { continue }
        if jsStartsWith(n, tempPrefix) {
          if isFile(st) && JSPath.basename(rel) != HubLayout.docsDir { unlink(path) }
          continue
        }
        if isDir(st) {
          if depth >= maxDepth {
            cut = true
            continue
          }
          visit(r, depth: depth + 1)
        } else if isFile(st) {
          out.append(r)
        }
      }
    }
    visit("", depth: 1)
    return (out, cut)
  }

  /// The bot-owned answer copy is exact: every file or link under `root` that is not in `keep` is removed (links are
  /// removed, never followed), then the folders left empty. Returns what was removed (relative paths).
  @discardableResult
  static func sweep(root: String, keep: Set<String>, maxDepth: Int = 12) -> [String] {
    // Only a real folder is swept: listing through a link would reach files elsewhere.
    guard let rs = lstat(root), isDir(rs) else { return [] }
    var removed: [String] = []
    func visit(_ rel: String, depth: Int) {
      let dir = rel.isEmpty ? root : JSPath.join(root, rel)
      guard let names = try? FS.readdir(dir) else { return }
      for n in names.sorted() {
        let r = rel.isEmpty ? n : "\(rel)/\(n)"
        let path = JSPath.join(root, r)
        guard let st = lstat(path) else { continue }
        if isDir(st) {
          if depth < maxDepth { visit(r, depth: depth + 1) }
          if !keep.contains(where: { jsStartsWith($0, r + "/") }) { _ = rmdir(path) }
        } else if !keep.contains(r) {
          if unlink(path) == 0 { removed.append(r) }
        }
      }
    }
    visit("", depth: 1)
    return removed
  }

  /// Stand-down: everything under the answer copy's root goes, then the root itself (a link or a file there is removed,
  /// never followed). Returns the removed files (relative paths).
  @discardableResult
  static func clear(_ root: String) -> [String] {
    guard let st = lstat(root) else { return [] }
    guard isDir(st) else {
      unlink(root)
      return [JSPath.basename(root)]
    }
    let removed = sweep(root: root, keep: [])
    _ = rmdir(root)
    return removed
  }
}
