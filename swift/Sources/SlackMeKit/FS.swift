import Foundation

/// node:fs as the TS code uses it, with Node's error messages ("ENOENT: no such file or directory, open '<p>'"), so
/// `(e as Error).message` reads the same. Modes apply on creation only, through the umask, as in Node.
public enum FS {
  /// A failed fs call: `code` ("ENOENT"…) and Node's message.
  public struct Failure: JSErrorConvertible, CustomStringConvertible, Equatable {
    public let code: String
    public let errno: Int32
    public let message: String
    public init(code: String, errno: Int32, message: String) {
      self.code = code
      self.errno = errno
      self.message = message
    }
    public var jsName: String { "Error" }
    public var jsMessage: String { message }
    public var description: String { message }
  }

  private static let descriptions: [Int32: (String, String)] = [
    ENOENT: ("ENOENT", "no such file or directory"), EACCES: ("EACCES", "permission denied"),
    EEXIST: ("EEXIST", "file already exists"), ENOTDIR: ("ENOTDIR", "not a directory"),
    EISDIR: ("EISDIR", "illegal operation on a directory"), ENOSPC: ("ENOSPC", "no space left on device"),
    EROFS: ("EROFS", "read-only file system"), EPERM: ("EPERM", "operation not permitted"),
    EMFILE: ("EMFILE", "too many open files"), ENOTEMPTY: ("ENOTEMPTY", "directory not empty"),
    EBUSY: ("EBUSY", "resource busy or locked"), EXDEV: ("EXDEV", "cross-device link not permitted"),
    EINVAL: ("EINVAL", "invalid argument"), ELOOP: ("ELOOP", "too many symbolic links encountered"),
    ENAMETOOLONG: ("ENAMETOOLONG", "name too long"), EIO: ("EIO", "i/o error"),
  ]

  /// Node's `<CODE>: <description>, <syscall> '<path>'[ -> '<dest>']`.
  public static func failure(_ err: Int32, _ syscall: String, _ path: String, dest: String? = nil) -> Failure {
    let (code, text) = descriptions[err] ?? ("E\(err)", String(cString: strerror(err)).lowercased())
    let tail = dest.map { " -> '\($0)'" } ?? ""
    return Failure(code: code, errno: err, message: "\(code): \(text), \(syscall) '\(path)'\(tail)")
  }

  /// fs.mkdirSync(dir, { recursive: true, mode }).
  public static func mkdirp(_ dir: String, mode: mode_t = 0o777) throws(Failure) {
    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: dir, isDirectory: &isDir) {
      if isDir.boolValue { return }
      throw failure(EEXIST, "mkdir", dir)
    }
    let parent = JSPath.dirname(dir)
    if parent != dir { try mkdirp(parent, mode: mode) }
    if mkdir(dir, mode) != 0 && errno != EEXIST { throw failure(errno, "mkdir", dir) }
  }

  /// fs.writeFileSync(path, bytes, { mode }): create/truncate.
  public static func writeFile(_ path: String, _ bytes: [UInt8], mode: mode_t = 0o666) throws(Failure) {
    try writeBytes(path, bytes, flags: O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, mode: mode)
  }

  /// fs.writeFileSync for text (UTF-8).
  public static func writeFile(_ path: String, _ text: String, mode: mode_t = 0o666) throws(Failure) {
    try writeFile(path, Array(text.utf8), mode: mode)
  }

  /// fs.appendFileSync(path, bytes, { mode }).
  public static func appendFile(_ path: String, _ bytes: [UInt8], mode: mode_t = 0o666) throws(Failure) {
    try writeBytes(path, bytes, flags: O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, mode: mode)
  }

  public static func appendFile(_ path: String, _ text: String, mode: mode_t = 0o666) throws(Failure) {
    try appendFile(path, Array(text.utf8), mode: mode)
  }

  private static func writeBytes(_ path: String, _ bytes: [UInt8], flags: Int32, mode: mode_t) throws(Failure) {
    let fd = open(path, flags, mode)
    guard fd >= 0 else { throw failure(errno, "open", path) }
    defer { close(fd) }
    var off = 0
    while off < bytes.count {
      let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + off, bytes.count - off) }
      if n < 0 {
        if errno == EINTR { continue }
        throw failure(errno, "write", path)
      }
      off += n
    }
  }

  /// fs.readFileSync(path).
  public static func readFile(_ path: String) throws(Failure) -> [UInt8] {
    let fd = open(path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else { throw failure(errno, "open", path) }
    defer { close(fd) }
    var out: [UInt8] = []
    var buf = [UInt8](repeating: 0, count: 65536)
    while true {
      let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress!, 65536) }
      if n < 0 {
        if errno == EINTR { continue }
        throw errno == EISDIR ? Failure(code: "EISDIR", errno: EISDIR, message: "EISDIR: illegal operation on a directory, read") : failure(errno, "read", path)
      }
      if n == 0 { break }
      out += buf[0..<n]
    }
    return out
  }

  /// fs.readFileSync(path, "utf8"): invalid UTF-8 becomes U+FFFD; a BOM is kept.
  public static func readText(_ path: String) throws(Failure) -> String {
    String(decoding: try readFile(path), as: UTF8.self)
  }

  /// fs.renameSync(from, to).
  public static func rename(_ from: String, _ to: String) throws(Failure) {
    if Darwin.rename(from, to) != 0 { throw failure(errno, "rename", from, dest: to) }
  }

  /// fs.existsSync(path).
  public static func exists(_ path: String) -> Bool { access(path, F_OK) == 0 }

  public struct Stat: Sendable, Equatable {
    public var size: Int
    /// mtime in ms with Node's fraction (mtimeMs).
    public var mtimeMs: Double
    public var mode: mode_t
    public var isDirectory: Bool
    public var inode: UInt64
  }

  /// fs.statSync(path).
  public static func stat(_ path: String) throws(Failure) -> Stat {
    var st = Darwin.stat()
    guard lstatFollow(path, &st) == 0 else { throw failure(errno, "stat", path) }
    let mtime = Double(st.st_mtimespec.tv_sec) * 1000 + Double(st.st_mtimespec.tv_nsec) / 1_000_000
    return Stat(size: Int(st.st_size), mtimeMs: mtime, mode: st.st_mode & 0o7777, isDirectory: (st.st_mode & S_IFMT) == S_IFDIR, inode: UInt64(st.st_ino))
  }

  private static func lstatFollow(_ path: String, _ st: inout Darwin.stat) -> Int32 {
    fstatat(AT_FDCWD, path, &st, 0)
  }

  /// fs.rmSync(path, { force: true, recursive }).
  public static func rm(_ path: String, recursive: Bool = false) {
    if recursive {
      try? FileManager.default.removeItem(atPath: path)
    } else {
      unlink(path)
    }
  }

  /// fs.readdirSync(dir) (names, sorted as the OS returns them; sort yourself where order matters).
  public static func readdir(_ dir: String) throws(Failure) -> [String] {
    do { return try FileManager.default.contentsOfDirectory(atPath: dir) } catch { throw failure(ENOENT, "scandir", dir) }
  }
}
