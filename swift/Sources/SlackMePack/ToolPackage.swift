// A tool package on disk (SlackMeKit ToolManifest, format 1), read for `slackme-bot tool …`: a folder
// `<id>.slackmetool/`, or a .zip holding exactly that one folder, unpacked with ditto into
// <inbox>/<fingerprint>/<id>.slackmetool (the inbox is the user's temp folder; the same zip lands in the same place,
// so the folder `tool inspect` names stays there for the later probe and install). This install's own folder of an
// installed package (<data>/tools/<id>, the path `tool list` prints) is one too: inspected again, and installed again
// from with new settings or tools.
//
// Read only: nothing in the package runs here. The checks besides the manifest's own rules:
//   - no link (symlink) and nothing but files and folders anywhere in it (a link could carry a private file into
//     answer knowledge); at most 10000 entries and 512 MB; the zip's entries are checked the same way before unpacking
//     (no absolute path or "..", no encryption, one top folder) and the unpacked folder again after;
//   - the folder's name is "<id>.slackmetool" (an installed one's: "<id>");
//   - the command is a regular executable file: a Mach-O, which must carry a valid signature (ad-hoc is fine) when it
//     has arm64 code and this Mac runs arm64 (macOS kills unsigned arm64 code), or a #! script (never signed, runs);
//     `signed` is `codesign --verify` passing on a Mach-O;
//   - the guide is a UTF-8 file of at most 256 KB; icon.png a PNG of at most 1 MB;
//   - quarantined: com.apple.quarantine on the folder, anything in it or the zip it came from (ditto carries the zip's
//     onto what it unpacks; it is copied there again in case it did not).
import Darwin
import Foundation
import SlackMeKit

/// What one `tool` run works with. The command builds it from the bot's paths and env; tests use scratch folders.
public struct ToolContext: Sendable {
  public var paths: Paths
  /// The bot's environment (process env + .env): the probe's PATH, the settings' secret check.
  public var env: BotEnv
  /// The owner's home: the server's HOME, `~/` in paths.
  public var home: String
  /// Relative package paths resolve against it.
  public var cwd: String
  /// Where zips are unpacked.
  public var inbox: String
  /// This Mac runs arm64 code (Apple silicon), so unsigned arm64 code cannot run.
  public var arm64Host: Bool
  /// probe's tools/list.
  public var listTimeout: Duration
  public var pid: Int32
  /// The bot log (stderr for the command).
  public var log: @Sendable (String) -> Void

  public init(
    paths: Paths, env: BotEnv, home: String, cwd: String = JSPath.currentDirectory(), inbox: String = ToolContext.defaultInbox,
    arm64Host: Bool = ToolContext.nativeArm64, listTimeout: Duration = .seconds(20), pid: Int32 = getpid(),
    log: @escaping @Sendable (String) -> Void = { Log.write("tool", $0) }
  ) {
    self.paths = paths
    self.env = env
    self.home = home
    self.cwd = cwd
    self.inbox = inbox
    self.arm64Host = arm64Host
    self.listTimeout = listTimeout
    self.pid = pid
    self.log = log
  }

  /// <the user's temp folder>/slackme-tools.
  public static var defaultInbox: String { JSPath.join(NSTemporaryDirectory(), "slackme-tools") }

  public static var nativeArm64: Bool {
    #if arch(arm64)
      return true
    #else
      return false
    #endif
  }
}

/// A package read from disk.
public struct ToolPackage: Sendable {
  /// The `<id>.slackmetool` folder (a zip's, unpacked), absolute.
  public var root: String
  public var manifest: ToolManifest
  /// Every rule the manifest and the files break (none: it can be probed and installed).
  public var problems: [String]
  public var quarantined: Bool
  /// The command is a Mach-O with a valid signature.
  public var signed: Bool
  /// The manifest names a guide that is there.
  public var guide: Bool
  /// icon.png is there and a PNG.
  public var icon: Bool
}

/// Why a path is no package at all (no manifest to show): one or more problem lines.
public struct ToolRefusal: Error, Sendable, Equatable {
  public var problems: [String]
  public init(_ problems: [String]) { self.problems = problems }
  public init(_ problem: String) { problems = [problem] }
}

public enum ToolFiles {
  public static let maxEntries = 10_000
  public static let maxBytes: Int64 = 512 << 20
  static let maxDepth = 32
  public static let guideMax = 256 * 1024
  public static let iconMax = 1 << 20
  public static let quarantineName = "com.apple.quarantine"

  enum Text {
    static func notFound(_ p: String) -> String { "파일이나 폴더가 없어요: \(jsSlice(p, 0, 200))" }
    static let notPackage = "도구 패키지가 아니에요 · <id>.slackmetool 폴더나 그 폴더 하나만 담은 zip을 골라 주세요"
    static let noManifest = "\(ToolLayout.manifestName)이 없어요 · 도구 패키지가 아니에요"
    static let manifestNotFile = "\(ToolLayout.manifestName)이 일반 파일이 아니에요"
    static let manifestTooBig = "\(ToolLayout.manifestName)이 너무 커요 (256KB까지)"
    static let manifestNotJSON = "\(ToolLayout.manifestName)을 읽지 못했어요 (JSON 형식이 아니에요)"
    static func link(_ rel: String) -> String { "패키지 안에 링크(symlink)가 있어요: \(jsSlice(rel, 0, 120)) · 링크 없이 실제 파일로 담아 주세요" }
    static func special(_ rel: String) -> String { "패키지 안에 파일도 폴더도 아닌 것이 있어요: \(jsSlice(rel, 0, 120))" }
    static let tooMany = "패키지 안의 파일이 너무 많거나 너무 깊어요 (\(maxEntries)개까지)"
    static func unreadable(_ rel: String) -> String { "읽을 수 없는 폴더가 있어요: \(jsSlice(rel, 0, 120))" }
    static let tooBig = "패키지가 너무 커요 (512MB까지)"
    static func folderName(_ name: String, _ id: String, expected: String) -> String {
      "폴더 이름이 \(jsSlice(name, 0, 80))인데 id는 \(id)예요 · \(expected)이어야 해요"
    }
    static func missing(_ rel: String) -> String { "\(rel): 패키지에 없어요" }
    static func notFile(_ rel: String) -> String { "\(rel): 일반 파일이 아니에요" }
    static func notExecutable(_ rel: String) -> String { "\(rel): 실행 권한이 없어요 (chmod +x)" }
    static func notRunnable(_ rel: String) -> String { "\(rel): macOS 실행 파일(Mach-O)이나 #! 스크립트가 아니에요" }
    static func unsigned(_ rel: String) -> String {
      "\(rel): 서명이 없는 arm64 실행 파일이라 이 맥에서 실행되지 않아요 · 만든 사람이 서명해야 해요 (ad-hoc 서명 codesign -s -도 괜찮아요)"
    }
    static func guideTooBig(_ rel: String) -> String { "\(rel): 너무 커요 (256KB까지)" }
    static func guideNotText(_ rel: String) -> String { "\(rel): UTF-8 텍스트가 아니에요" }
    static let iconNotPNG = "icon.png: PNG 그림이 아니에요"
    static let iconTooBig = "icon.png: 너무 커요 (1MB까지)"
    static let zipUnreadable = "zip을 읽지 못했어요 · 압축이 깨졌거나 너무 커요"
    static let zipOneFolder = "zip 안에는 <id>.slackmetool 폴더 하나만 있어야 해요"
    static func zipPath(_ name: String) -> String { "zip 안의 경로가 이상해요: \(jsSlice(name, 0, 120))" }
    static let zipEncrypted = "암호가 걸린 zip은 열 수 없어요"
    static let zipFailed = "zip을 풀지 못했어요"
  }

  // MARK: opening

  /// The package at `path` (a folder, or a zip unpacked into the inbox): its manifest and problems, or why it is none.
  public static func open(_ path: String, _ ctx: ToolContext) async -> Result<ToolPackage, ToolRefusal> {
    let given = JSPath.resolve([expandHome(path, home: ctx.home)], cwd: ctx.cwd)
    guard let real = realPath(given) else { return .failure(ToolRefusal(Text.notFound(path))) }
    var st = Darwin.stat()
    guard lstat(real, &st) == 0 else { return .failure(ToolRefusal(Text.notFound(path))) }
    var root = real
    var zipQuarantine = false
    var installed = false
    switch st.st_mode & S_IFMT {
    case S_IFDIR:
      installed = isInstalledFolder(real, ctx)
      guard installed || jsEndsWith(JSPath.basename(real), ToolLayout.folderSuffix) else { return .failure(ToolRefusal(Text.notPackage)) }
    case S_IFREG:
      switch await unzip(real, ctx) {
      case let .success(r):
        root = r.root
        zipQuarantine = r.quarantined
      case let .failure(f): return .failure(f)
      }
    default:
      return .failure(ToolRefusal(Text.notPackage))
    }
    return await read(root, ctx, zipQuarantined: zipQuarantine, installed: installed)
  }

  /// `real` (resolved) is this install's folder of an installed package: <data>/tools/<id>.
  static func isInstalledFolder(_ real: String, _ ctx: ToolContext) -> Bool {
    guard ToolManifest.idPattern.test(JSPath.basename(real)), let tools = realPath(ToolLayout.toolsDir(ctx.paths)) else { return false }
    return jsStrictEquals(JSPath.dirname(real), tools)
  }

  /// The package in folder `root` (`installed`: this install's folder of it, named <id>).
  static func read(_ root: String, _ ctx: ToolContext, zipQuarantined: Bool, installed: Bool = false) async -> Result<ToolPackage, ToolRefusal> {
    let file = JSPath.join(root, ToolLayout.manifestName)
    var st = Darwin.stat()
    guard lstat(file, &st) == 0 else { return .failure(ToolRefusal(Text.noManifest)) }
    guard (st.st_mode & S_IFMT) == S_IFREG else { return .failure(ToolRefusal(Text.manifestNotFile)) }
    guard st.st_size <= ToolLayout.manifestMax else { return .failure(ToolRefusal(Text.manifestTooBig)) }
    guard let bytes = try? FS.readFile(file), let json = try? JSONParser.parse(String(decoding: bytes, as: UTF8.self)), case .object = json else {
      return .failure(ToolRefusal(Text.manifestNotJSON))
    }
    let (m, manifestProblems) = ToolManifest.parse(json)
    var problems: [String] = []
    let tree = walk(root)
    problems += tree.problems
    problems += manifestProblems
    let name = JSPath.basename(root)
    let expected = installed ? m.id : m.id + ToolLayout.folderSuffix
    if ToolManifest.idPattern.test(m.id) && !jsStrictEquals(name, expected) { problems.append(Text.folderName(name, m.id, expected: expected)) }
    var signed = false
    if ToolManifest.isCommandPath(m.command) {
      let check = await command(JSPath.join(root, m.command), rel: m.command, arm64Host: ctx.arm64Host)
      problems += check.problems
      signed = check.signed
    }
    var guide = false
    if let g = m.guide, ToolManifest.isGuidePath(g) {
      if let why = guideProblem(JSPath.join(root, g), rel: g) { problems.append(why) } else { guide = true }
    }
    var icon = false
    let iconFile = JSPath.join(root, "icon.png")
    if lexists(iconFile) {
      if let why = iconProblem(iconFile) { problems.append(why) } else { icon = true }
    }
    let quarantined = zipQuarantined || quarantine(root) != nil || tree.items.contains { quarantine(JSPath.join(root, $0.rel)) != nil }
    return .success(ToolPackage(root: root, manifest: m, problems: problems, quarantined: quarantined, signed: signed, guide: guide, icon: icon))
  }

  // MARK: the tree

  struct Item: Sendable {
    var rel: String
    var type: mode_t
    var size: Int64
  }

  /// Every entry under `root` (lstat: links are not followed), with the tree's problems: links, anything but files and
  /// folders, too many entries or levels, too many bytes.
  static func walk(_ root: String) -> (items: [Item], problems: [String]) {
    var items: [Item] = []
    var problems: [String] = []
    var bytes: Int64 = 0
    var overflow = false
    func visit(_ dir: String, _ prefix: String, depth: Int) {
      guard !overflow else { return }
      guard depth <= maxDepth else {
        overflow = true
        return
      }
      guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else {
        problems.append(Text.unreadable(prefix.isEmpty ? "." : prefix))
        return
      }
      for n in names.jsSorted() {
        let rel = prefix.isEmpty ? n : "\(prefix)/\(n)"
        let full = JSPath.join(dir, n)
        var st = Darwin.stat()
        guard lstat(full, &st) == 0 else { continue }
        let type = st.st_mode & S_IFMT
        items.append(Item(rel: rel, type: type, size: Int64(st.st_size)))
        if items.count > maxEntries {
          overflow = true
          return
        }
        switch type {
        case S_IFDIR: visit(full, rel, depth: depth + 1)
        case S_IFREG: bytes += Int64(st.st_size)
        case S_IFLNK: problems.append(Text.link(rel))
        default: problems.append(Text.special(rel))
        }
      }
    }
    visit(root, "", depth: 0)
    if overflow { problems.append(Text.tooMany) }
    if bytes > maxBytes { problems.append(Text.tooBig) }
    return (items, problems)
  }

  // MARK: the command, guide and icon

  /// What a command file is.
  enum Kind: Equatable {
    case script
    case machO(arm64: Bool)
    case other
  }

  static func kind(_ file: String) -> Kind {
    guard let h = FileHandle(forReadingAtPath: file) else { return .other }
    defer { try? h.close() }
    let b = [UInt8]((try? h.read(upToCount: 4096)) ?? Data())
    if b.count >= 2 && b[0] == 0x23 && b[1] == 0x21 { return .script }
    guard b.count >= 8 else { return .other }
    let arm64: UInt32 = 0x0100_000C
    switch le32(b, 0) {
    case 0xFEED_FACF, 0xFEED_FACE: return .machO(arm64: le32(b, 4) == arm64)
    default: break
    }
    let magic = be32(b, 0)
    guard magic == 0xCAFE_BABE || magic == 0xCAFE_BABF else { return .other }
    let n = Int(be32(b, 4))
    guard n > 0 && n <= 30 else { return .other }  // 0xCAFEBABE is a Java class too: its "count" is a version (45+)
    let size = magic == 0xCAFE_BABF ? 32 : 20
    var arm = false
    for i in 0..<n where 8 + i * size + 4 <= b.count {
      if be32(b, 8 + i * size) == arm64 { arm = true }
    }
    return .machO(arm64: arm)
  }

  static func le32(_ b: [UInt8], _ i: Int) -> UInt32 {
    guard i + 4 <= b.count else { return 0 }
    return UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
  }

  static func be32(_ b: [UInt8], _ i: Int) -> UInt32 {
    guard i + 4 <= b.count else { return 0 }
    return UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
  }

  static func le16(_ b: [UInt8], _ i: Int) -> UInt16 {
    guard i + 2 <= b.count else { return 0 }
    return UInt16(b[i]) | UInt16(b[i + 1]) << 8
  }

  /// `codesign --verify` passes (a valid signature; ad-hoc counts).
  static func verifySignature(_ file: String) async -> Bool {
    guard let r = try? await ProcessRunner.run(ProcessSpec(
      "/usr/bin/codesign", ["--verify", file], environment: ["PATH": "/usr/bin:/bin"], timeout: .seconds(30), killGrace: .seconds(2),
      stdoutLimit: 16 << 10, stderrLimit: 16 << 10))
    else { return false }
    return !r.timedOut && r.exitCode == 0
  }

  /// The command file's problems (none: it can run here) and whether it is a signed Mach-O.
  public static func command(_ file: String, rel: String, arm64Host: Bool) async -> (problems: [String], signed: Bool) {
    var st = Darwin.stat()
    guard lstat(file, &st) == 0 else { return ([Text.missing(rel)], false) }
    guard (st.st_mode & S_IFMT) == S_IFREG else { return ([Text.notFile(rel)], false) }
    guard st.st_mode & 0o111 != 0, access(file, X_OK) == 0 else { return ([Text.notExecutable(rel)], false) }
    switch kind(file) {
    case .script: return ([], false)
    case .other: return ([Text.notRunnable(rel)], false)
    case let .machO(arm64):
      let signed = await verifySignature(file)
      return (!signed && arm64 && arm64Host ? [Text.unsigned(rel)] : [], signed)
    }
  }

  static func guideProblem(_ file: String, rel: String) -> String? {
    var st = Darwin.stat()
    guard lstat(file, &st) == 0 else { return Text.missing(rel) }
    guard (st.st_mode & S_IFMT) == S_IFREG else { return Text.notFile(rel) }
    guard st.st_size <= guideMax else { return Text.guideTooBig(rel) }
    guard let b = try? FS.readFile(file), String(data: Data(b), encoding: .utf8) != nil, !b.contains(0) else { return Text.guideNotText(rel) }
    return nil
  }

  static func iconProblem(_ file: String) -> String? {
    var st = Darwin.stat()
    guard lstat(file, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return Text.notFile("icon.png") }
    guard st.st_size <= iconMax else { return Text.iconTooBig }
    guard let h = FileHandle(forReadingAtPath: file) else { return Text.iconNotPNG }
    defer { try? h.close() }
    let b = [UInt8]((try? h.read(upToCount: 8)) ?? Data())
    return b == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] ? nil : Text.iconNotPNG
  }

  // MARK: quarantine

  /// The com.apple.quarantine value of `path` itself (links not followed), or nil.
  public static func quarantine(_ path: String) -> [UInt8]? {
    let n = getxattr(path, quarantineName, nil, 0, 0, XATTR_NOFOLLOW)
    guard n >= 0 else { return nil }
    var buf = [UInt8](repeating: 0, count: max(n, 1))
    let m = getxattr(path, quarantineName, &buf, buf.count, 0, XATTR_NOFOLLOW)
    return m >= 0 ? Array(buf.prefix(m)) : nil
  }

  /// Removes com.apple.quarantine from `root` and everything in it.
  public static func unquarantine(_ root: String) {
    removexattr(root, quarantineName, XATTR_NOFOLLOW)
    for i in walk(root).items { removexattr(JSPath.join(root, i.rel), quarantineName, XATTR_NOFOLLOW) }
  }

  /// Puts `value` on `root` and everything in it that has none.
  static func quarantine(_ root: String, with value: [UInt8]) {
    for p in [root] + walk(root).items.map({ JSPath.join(root, $0.rel) }) where quarantine(p) == nil {
      _ = value.withUnsafeBytes { setxattr(p, quarantineName, $0.baseAddress, value.count, 0, XATTR_NOFOLLOW) }
    }
  }

  // MARK: zips

  struct ZipEntry: Sendable, Equatable {
    var name: String
    var size: UInt64
    var link: Bool
    var encrypted: Bool
  }

  /// A zip's central directory: its entries and a fingerprint of it (nil: no zip this reads; zip64 is not read).
  static func zipEntries(_ file: String) -> (entries: [ZipEntry], fingerprint: String)? {
    guard let h = FileHandle(forReadingAtPath: file) else { return nil }
    defer { try? h.close() }
    guard let size = try? h.seekToEnd(), size >= 22 else { return nil }
    let tailLength = min(size, 22 + 65535)
    guard (try? h.seek(toOffset: size - tailLength)) != nil, let tailData = try? h.read(upToCount: Int(tailLength)) else { return nil }
    let tail = [UInt8](tailData)
    guard tail.count == Int(tailLength) else { return nil }
    var eocd = -1
    var i = tail.count - 22
    while i >= 0 {
      if tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 0x05 && tail[i + 3] == 0x06 && i + 22 + Int(le16(tail, i + 20)) == tail.count {
        eocd = i
        break
      }
      i -= 1
    }
    guard eocd >= 0 else { return nil }
    let count = Int(le16(tail, eocd + 10))
    let cdSize = UInt64(le32(tail, eocd + 12))
    let cdOffset = UInt64(le32(tail, eocd + 16))
    let eocdOffset = size - tailLength + UInt64(eocd)
    guard count != 0xFFFF, cdSize != 0xFFFF_FFFF, cdOffset != 0xFFFF_FFFF, cdOffset + cdSize <= eocdOffset, count <= maxEntries + 1 else { return nil }
    guard (try? h.seek(toOffset: cdOffset)) != nil, let cdData = try? h.read(upToCount: Int(cdSize)) else { return nil }
    let cd = [UInt8](cdData)
    guard cd.count == Int(cdSize) else { return nil }
    var entries: [ZipEntry] = []
    var p = 0
    for _ in 0..<count {
      guard p + 46 <= cd.count, le32(cd, p) == 0x0201_4B50 else { return nil }
      let flags = le16(cd, p + 8)
      let uncompressed = le32(cd, p + 24)
      let nameLength = Int(le16(cd, p + 28))
      let extraLength = Int(le16(cd, p + 30))
      let commentLength = Int(le16(cd, p + 32))
      let madeBy = le16(cd, p + 4) >> 8
      let external = le32(cd, p + 38)
      guard uncompressed != 0xFFFF_FFFF, p + 46 + nameLength <= cd.count else { return nil }
      let name = String(decoding: cd[(p + 46)..<(p + 46 + nameLength)], as: UTF8.self)
      // Unix (3) and macOS (19) makers keep the mode in the high half of the external attributes.
      let link = (madeBy == 3 || madeBy == 19) && (external >> 16) & 0o170000 == 0o120000
      entries.append(ZipEntry(name: name, size: UInt64(uncompressed), link: link, encrypted: flags & 1 != 0))
      p += 46 + nameLength + extraLength + commentLength
    }
    let fingerprint = jsSlice(sha256Hex(bytes: cd + Array(tail[eocd...]) + Array("\(size)".utf8)), 0, 16)
    return (entries, fingerprint)
  }

  /// The one top folder of a zip's entries (junk macOS adds aside), or why the entries are no package.
  static func zipTop(_ entries: [ZipEntry]) -> Result<String, ToolRefusal> {
    if entries.count > maxEntries { return .failure(ToolRefusal(Text.tooMany)) }
    if entries.reduce(UInt64(0), { $0 + $1.size }) > UInt64(maxBytes) { return .failure(ToolRefusal(Text.tooBig)) }
    if entries.contains(where: \.encrypted) { return .failure(ToolRefusal(Text.zipEncrypted)) }
    var top: String?
    var nested = false
    for e in entries {
      let segments = jsSplit(e.name, "/")
      if jsStartsWith(e.name, "/") || jsIncludes(e.name, "\\") || jsIncludes(e.name, "\u{0}")
        || segments.contains(where: { jsStrictEquals($0, "..") || jsStrictEquals($0, ".") })
      {
        return .failure(ToolRefusal(Text.zipPath(e.name)))
      }
      if jsStrictEquals(segments[0], "__MACOSX") || (segments.count == 1 && jsStrictEquals(segments[0], ".DS_Store")) { continue }
      if e.link { return .failure(ToolRefusal(Text.link(e.name))) }
      if let t = top, !jsStrictEquals(t, segments[0]) { return .failure(ToolRefusal(Text.zipOneFolder)) }
      top = segments[0]
      if segments.count > 1 { nested = true }
    }
    guard let top, nested, jsEndsWith(top, ToolLayout.folderSuffix) else { return .failure(ToolRefusal(Text.zipOneFolder)) }
    return .success(top)
  }

  /// Unpacks the zip at `file` into <inbox>/<fingerprint>/ (replacing what an earlier run left there) with ditto, then
  /// checks what came out.
  static func unzip(_ file: String, _ ctx: ToolContext) async -> Result<(root: String, quarantined: Bool), ToolRefusal> {
    guard let (entries, fingerprint) = zipEntries(file) else {
      return .failure(ToolRefusal(lexists(file) && isZipMagic(file) ? Text.zipUnreadable : Text.notPackage))
    }
    let top: String
    switch zipTop(entries) {
    case let .success(t): top = t
    case let .failure(f): return .failure(f)
    }
    let dest = JSPath.join(ctx.inbox, fingerprint)
    FS.rm(dest, recursive: true)
    do {
      try FS.mkdirp(ctx.inbox, mode: 0o700)
      try FS.mkdirp(dest, mode: 0o700)
    } catch {
      return .failure(ToolRefusal(Text.zipFailed))
    }
    let r = try? await ProcessRunner.run(ProcessSpec(
      "/usr/bin/ditto", ["-x", "-k", file, dest], environment: ["PATH": "/usr/bin:/bin", "HOME": ctx.home], timeout: .seconds(120),
      killGrace: .seconds(2), stdoutLimit: 16 << 10, stderrLimit: 16 << 10))
    guard let r, !r.timedOut, r.exitCode == 0 else {
      FS.rm(dest, recursive: true)
      return .failure(ToolRefusal(Text.zipFailed))
    }
    let names = ((try? FileManager.default.contentsOfDirectory(atPath: dest)) ?? []).filter {
      !jsStrictEquals($0, "__MACOSX") && !jsStrictEquals($0, ".DS_Store")
    }
    let root = JSPath.join(dest, top)
    var st = Darwin.stat()
    guard names.count == 1, jsStrictEquals(names[0], top), lstat(root, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
      return .failure(ToolRefusal(Text.zipOneFolder))
    }
    let q = quarantine(file)
    if let q { quarantine(root, with: q) }
    return .success((root, q != nil))
  }

  static func isZipMagic(_ file: String) -> Bool {
    guard let h = FileHandle(forReadingAtPath: file) else { return false }
    defer { try? h.close() }
    let b = [UInt8]((try? h.read(upToCount: 4)) ?? Data())
    return b == [0x50, 0x4B, 0x03, 0x04] || b == [0x50, 0x4B, 0x05, 0x06]
  }

  // MARK: small things

  static func lexists(_ path: String) -> Bool {
    var st = Darwin.stat()
    return lstat(path, &st) == 0
  }

  /// realpath(3), or nil when it does not exist.
  static func realPath(_ path: String) -> String? {
    guard let p = realpath(path, nil) else { return nil }
    defer { free(p) }
    return String(cString: p)
  }
}
