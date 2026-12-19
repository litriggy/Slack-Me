import Darwin
import Foundation
import os

/// One child process to run (TS: child_process.spawn with stdio pipes).
public struct ProcessSpec: Sendable {
  /// A path, or a name looked up on the CHILD's PATH (environment["PATH"], else ours), as Node does.
  public var executable: String
  public var arguments: [String]
  /// Exactly this environment: nothing is inherited.
  public var environment: [String: String]
  /// The child's working directory (nil: ours).
  public var cwd: String?
  /// Written to stdin, then stdin is closed (TS `p.stdin.end(input)`); EPIPE from an early exit is ignored.
  public var stdin: [UInt8]
  /// SIGTERM at the deadline, then SIGKILL `killGrace` later if it is still there.
  public var timeout: Duration?
  public var killGrace: Duration
  /// Bytes of stdout / stderr kept (the rest is read and dropped; `stdoutTruncated` says so).
  public var stdoutLimit: Int
  public var stderrLimit: Int
  /// Extra child descriptors (e.g. 3) collected like stdout.
  public var extraOutputFDs: [Int32]
  /// Where the child is tracked for shutdown (`ChildRegistry.shared.terminateAll()`); nil: untracked.
  public var registry: ChildRegistry?

  public init(
    _ executable: String, _ arguments: [String] = [], environment: [String: String], cwd: String? = nil,
    stdin: [UInt8] = [], timeout: Duration? = nil, killGrace: Duration = .seconds(5), stdoutLimit: Int = 64 << 20,
    stderrLimit: Int = 64 << 20, extraOutputFDs: [Int32] = [], registry: ChildRegistry? = .shared
  ) {
    self.executable = executable
    self.arguments = arguments
    self.environment = environment
    self.cwd = cwd
    self.stdin = stdin
    self.timeout = timeout
    self.killGrace = killGrace
    self.stdoutLimit = stdoutLimit
    self.stderrLimit = stderrLimit
    self.extraOutputFDs = extraOutputFDs
    self.registry = registry
  }

  /// The same with text on stdin.
  public init(
    _ executable: String, _ arguments: [String] = [], environment: [String: String], cwd: String? = nil, input: String,
    timeout: Duration? = nil
  ) {
    self.init(executable, arguments, environment: environment, cwd: cwd, stdin: Array(input.utf8), timeout: timeout)
  }
}

/// How it ended. TS 'close' gives (code, signal): code is nil when a signal ended it.
public struct ProcessResult: Sendable, Equatable {
  public var exitCode: Int32?
  public var signal: Int32?
  public var stdout: [UInt8]
  public var stderr: [UInt8]
  public var extra: [Int32: [UInt8]]
  /// The timeout fired (SIGTERM was sent).
  public var timedOut: Bool
  public var stdoutTruncated: Bool
  public var pid: pid_t

  /// UTF-8 text (invalid bytes → U+FFFD), as Buffer.toString("utf8").
  public var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
  public var stderrText: String { String(decoding: stderr, as: UTF8.self) }
  /// TS `code ?? -1`.
  public var codeOrMinusOne: Int32 { exitCode ?? -1 }
}

/// A spawn that could not start (Node: `spawn <cmd> ENOENT`, code ENOENT).
public struct ProcessError: JSErrorConvertible, CustomStringConvertible, Equatable {
  public let code: String
  public let message: String
  public init(code: String, message: String) {
    self.code = code
    self.message = message
  }
  public var jsName: String { "Error" }
  public var jsMessage: String { message }
  public var description: String { message }
}

/// Children alive right now, so shutdown can stop them (review.ts killReviewChildren, poll.ts shutdown).
public final class ChildRegistry: Sendable {
  public static let shared = ChildRegistry()
  private let pids = OSAllocatedUnfairLock<Set<pid_t>>(initialState: [])
  public init() {}
  func add(_ pid: pid_t) { pids.withLock { _ = $0.insert(pid) } }
  func remove(_ pid: pid_t) { pids.withLock { _ = $0.remove(pid) } }
  public var alive: [pid_t] { pids.withLock { Array($0) }.sorted() }
  /// Signals every tracked child (SIGTERM by default).
  public func terminateAll(_ sig: Int32 = SIGTERM) { for p in alive { kill(p, sig) } }
}

public enum ProcessRunner {
  private static let ignoreSigpipe: Void = { signal(SIGPIPE, SIG_IGN) }()

  /// The executable for `name`: a path is used as given; a bare name is searched on `path` (":"-separated).
  public static func resolveExecutable(_ name: String, path: String?) -> String? {
    if name.contains("/") { return name }
    for dir in (path ?? "").split(separator: ":", omittingEmptySubsequences: false) {
      let d = dir.isEmpty ? "." : String(dir)
      let full = d + "/" + name
      var st = Darwin.stat()
      if access(full, X_OK) == 0, fstatat(AT_FDCWD, full, &st, 0) == 0, (st.st_mode & S_IFMT) == S_IFREG { return full }
    }
    return nil
  }

  /// Runs to the end (output collected), off the cooperative thread pool. Task cancellation sends SIGTERM.
  public static func run(_ spec: ProcessSpec) async throws -> ProcessResult {
    let child = try Child.spawn(spec, streaming: false)
    return await withTaskCancellationHandler {
      await withCheckedContinuation { cont in
        let t = Thread { cont.resume(returning: child.pump()) }
        t.name = "slackme-child-\(child.pid)"
        t.start()
      }
    } onCancel: {
      child.terminate()
    }
  }

  /// Starts a child with streamed stdin/stdout (an MCP server for one use). Output arrives as lines.
  public static func start(_ spec: ProcessSpec) throws -> RunningProcess {
    let child = try Child.spawn(spec, streaming: true)
    let rp = RunningProcess(child)
    let t = Thread { rp.finish(child.pump()) }
    t.name = "slackme-child-\(child.pid)"
    t.start()
    return rp
  }

  // MARK: the child

  final class Child: @unchecked Sendable {  // fields set once at spawn; the queue/lines behind locks
    let pid: pid_t
    let spec: ProcessSpec
    let streaming: Bool
    var stdinFd: Int32
    var outputs: [(childFd: Int32, fd: Int32, limit: Int)]
    let wake: (read: Int32, write: Int32)
    let pending = OSAllocatedUnfairLock<(bytes: [UInt8], close: Bool)>(initialState: ([], false))
    let termRequested = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// The wake pipe is open until the pump ends: a poke after that (terminate or write on a child that is gone) must
    /// not write into a descriptor number the process may have reused.
    let wakeOpen = OSAllocatedUnfairLock<Bool>(initialState: true)
    var onLine: (@Sendable (Int32, String) -> Void)?

    init(pid: pid_t, spec: ProcessSpec, streaming: Bool, stdinFd: Int32, outputs: [(Int32, Int32, Int)], wake: (Int32, Int32)) {
      self.pid = pid
      self.spec = spec
      self.streaming = streaming
      self.stdinFd = stdinFd
      self.outputs = outputs.map { (childFd: $0.0, fd: $0.1, limit: $0.2) }
      self.wake = wake
    }

    /// A pipe whose parent end is moved above the child's fd range (so dup2 never lands on itself) and close-on-exec.
    private static func pipePair() throws -> (read: Int32, write: Int32) {
      var fds: [Int32] = [0, 0]
      guard pipe(&fds) == 0 else { throw ProcessError(code: "EMFILE", message: "pipe: \(String(cString: strerror(errno)))") }
      let r = fcntl(fds[0], F_DUPFD_CLOEXEC, 64)
      let w = fcntl(fds[1], F_DUPFD_CLOEXEC, 64)
      close(fds[0])
      close(fds[1])
      return (r, w)
    }

    static func spawn(_ spec: ProcessSpec, streaming: Bool) throws -> Child {
      _ = ProcessRunner.ignoreSigpipe
      let path = spec.environment["PATH"] ?? ProcessInfo.processInfo.environment["PATH"]
      guard let exe = ProcessRunner.resolveExecutable(spec.executable, path: path) else {
        throw ProcessError(code: "ENOENT", message: "spawn \(spec.executable) ENOENT")
      }
      let input = try pipePair()
      var outs: [(Int32, Int32, Int)] = []
      var childEnds: [(Int32, Int32)] = [(input.read, 0)]
      let wanted: [(Int32, Int)] = [(1, spec.stdoutLimit), (2, spec.stderrLimit)] + spec.extraOutputFDs.map { ($0, spec.stdoutLimit) }
      for (childFd, limit) in wanted {
        let p = try pipePair()
        outs.append((childFd, p.read, limit))
        childEnds.append((p.write, childFd))
      }
      let wake = try pipePair()

      var fa: posix_spawn_file_actions_t?
      posix_spawn_file_actions_init(&fa)
      defer { posix_spawn_file_actions_destroy(&fa) }
      for (fd, target) in childEnds { posix_spawn_file_actions_adddup2(&fa, fd, target) }
      if let cwd = spec.cwd { posix_spawn_file_actions_addchdir_np(&fa, cwd) }

      var attr: posix_spawnattr_t?
      posix_spawnattr_init(&attr)
      defer { posix_spawnattr_destroy(&attr) }
      // Every other descriptor closed; signal dispositions and mask reset (we ignore SIGPIPE; the child must not).
      // No new process group: children stay in the bot's group, so the app's group signal reaches them too.
      posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
      var none = sigset_t()
      sigemptyset(&none)
      posix_spawnattr_setsigmask(&attr, &none)
      var all = sigset_t()
      sigfillset(&all)
      posix_spawnattr_setsigdefault(&attr, &all)

      let argv: [UnsafeMutablePointer<CChar>?] = ([spec.executable] + spec.arguments).map { strdup($0) } + [nil]
      let envp: [UnsafeMutablePointer<CChar>?] = spec.environment.sorted { $0.key < $1.key }.map { strdup("\($0.key)=\($0.value)") } + [nil]
      defer {
        argv.forEach { free($0) }
        envp.forEach { free($0) }
      }
      var pid: pid_t = 0
      let rc = posix_spawn(&pid, exe, &fa, &attr, argv, envp)
      for (fd, _) in childEnds { close(fd) }
      guard rc == 0 else {
        close(input.write)
        for o in outs { close(o.1) }
        close(wake.read)
        close(wake.write)
        let code = rc == ENOENT ? "ENOENT" : rc == EACCES ? "EACCES" : "E\(rc)"
        throw ProcessError(code: code, message: "spawn \(spec.executable) \(code)")
      }
      spec.registry?.add(pid)
      _ = fcntl(input.write, F_SETNOSIGPIPE, 1)
      for fd in [input.write, wake.read] + outs.map(\.1) { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
      let c = Child(pid: pid, spec: spec, streaming: streaming, stdinFd: input.write, outputs: outs, wake: wake)
      if !streaming {
        c.pending.withLock {
          $0.bytes = spec.stdin
          $0.close = true
        }
      }
      return c
    }

    func poke() {
      wakeOpen.withLock { isOpen in
        guard isOpen else { return }
        var b: UInt8 = 1
        _ = Darwin.write(wake.write, &b, 1)
      }
    }

    func terminate() {
      termRequested.withLock { $0 = true }
      poke()
    }

    /// The I/O loop: writes stdin, drains every output, enforces the timeout, reaps the child. Blocks its thread.
    func pump() -> ProcessResult {
      let start = ContinuousClock.now
      let deadline = spec.timeout.map { start + $0 }
      var termAt: ContinuousClock.Instant?
      var timedOut = false
      var collected: [Int32: [UInt8]] = [:]
      var truncated = false
      var lineBuf: [Int32: [UInt8]] = [:]
      var open = Set(outputs.map(\.fd))
      var status: Int32 = 0
      var reaped = false
      var reapedAt: ContinuousClock.Instant?
      var buf = [UInt8](repeating: 0, count: 65536)

      func emitLines(_ childFd: Int32, _ data: ArraySlice<UInt8>, final: Bool) {
        guard streaming, let onLine else { return }
        var b = (lineBuf[childFd] ?? []) + data
        while let nl = b.firstIndex(of: 0x0A) {
          onLine(childFd, String(decoding: b[..<nl], as: UTF8.self))
          b.removeSubrange(...nl)
        }
        if final, !b.isEmpty {
          onLine(childFd, String(decoding: b, as: UTF8.self))
          b = []
        }
        lineBuf[childFd] = b
      }

      while true {
        let now = ContinuousClock.now
        if termRequested.withLock({ $0 }), termAt == nil {
          kill(pid, SIGTERM)
          termAt = now
        }
        if let d = deadline, now >= d, termAt == nil {
          timedOut = true
          kill(pid, SIGTERM)
          termAt = now
        }
        if let t = termAt, now >= t + spec.killGrace, !reaped { kill(pid, SIGKILL) }
        if !reaped {
          var st: Int32 = 0
          let r = waitpid(pid, &st, WNOHANG)
          if r == pid || (r < 0 && errno == ECHILD) {
            reaped = true
            reapedAt = now
            status = st
            spec.registry?.remove(pid)
          }
        }
        // Done when every output is at EOF and the child is gone; a grandchild holding a pipe gets 2 s.
        if reaped, open.isEmpty || (reapedAt.map { now >= $0 + .seconds(2) } ?? false) { break }

        let (want, closeAfter) = pending.withLock { ($0.bytes.count, $0.close) }
        if stdinFd >= 0 && want == 0 && closeAfter {
          close(stdinFd)
          stdinFd = -1
        }
        var pfds: [pollfd] = open.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        pfds.append(pollfd(fd: wake.read, events: Int16(POLLIN), revents: 0))
        if stdinFd >= 0 && want > 0 { pfds.append(pollfd(fd: stdinFd, events: Int16(POLLOUT), revents: 0)) }
        _ = poll(&pfds, nfds_t(pfds.count), 50)

        for p in pfds where p.revents != 0 {
          if p.fd == wake.read {
            _ = buf.withUnsafeMutableBytes { read(wake.read, $0.baseAddress!, 64) }
          } else if p.fd == stdinFd {
            let chunk = pending.withLock { Array($0.bytes.prefix(65536)) }
            let n = chunk.withUnsafeBytes { Darwin.write(stdinFd, $0.baseAddress!, chunk.count) }
            if n > 0 {
              pending.withLock { $0.bytes.removeFirst(n) }
            } else if n < 0 && errno != EAGAIN && errno != EINTR {
              // EPIPE: the child is not reading stdin any more (TS ignores it too).
              pending.withLock {
                $0.bytes = []
                $0.close = true
              }
              close(stdinFd)
              stdinFd = -1
            }
          } else if let o = outputs.first(where: { $0.fd == p.fd }) {
            while true {
              let n = buf.withUnsafeMutableBytes { read(p.fd, $0.baseAddress!, 65536) }
              if n > 0 {
                var have = collected[o.childFd] ?? []
                let room = max(0, o.limit - have.count)
                if room < n { truncated = truncated || o.childFd == 1 }
                have += buf[0..<min(n, room)]
                collected[o.childFd] = have
                emitLines(o.childFd, buf[0..<n], final: false)
              } else if n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR) {
                emitLines(o.childFd, [], final: true)
                open.remove(p.fd)
                close(p.fd)
                break
              } else {
                break
              }
            }
          }
        }
      }
      for fd in open { close(fd) }
      if stdinFd >= 0 { close(stdinFd) }
      wakeOpen.withLock { isOpen in
        isOpen = false
        close(wake.read)
        close(wake.write)
      }
      let exited = (status & 0x7f) == 0
      return ProcessResult(
        exitCode: exited ? (status >> 8) & 0xff : nil, signal: exited ? nil : status & 0x7f,
        stdout: collected[1] ?? [], stderr: collected[2] ?? [],
        extra: collected.filter { $0.key > 2 }, timedOut: timedOut, stdoutTruncated: truncated, pid: pid)
    }
  }
}

/// A long-running child (ProcessRunner.start): write requests to stdin, read lines per descriptor, wait for the end.
public final class RunningProcess: Sendable {
  private let child: ProcessRunner.Child
  private let state = OSAllocatedUnfairLock<(result: ProcessResult?, waiters: [CheckedContinuation<ProcessResult, Never>])>(initialState: (nil, []))
  /// Lines from the child, tagged with its descriptor (1 stdout, 2 stderr, 3… extra).
  public let lines: AsyncStream<(fd: Int32, line: String)>
  private let linesCont: AsyncStream<(fd: Int32, line: String)>.Continuation

  init(_ child: ProcessRunner.Child) {
    self.child = child
    (lines, linesCont) = AsyncStream.makeStream(of: (fd: Int32, line: String).self)
    let cont = linesCont
    child.onLine = { fd, line in cont.yield((fd, line)) }
  }

  public var pid: pid_t { child.pid }

  /// Queues bytes for stdin.
  public func write(_ bytes: [UInt8]) {
    child.pending.withLock { $0.bytes += bytes }
    child.poke()
  }

  public func write(_ text: String) { write(Array(text.utf8)) }

  /// Closes stdin once everything queued is written.
  public func closeStdin() {
    child.pending.withLock { $0.close = true }
    child.poke()
  }

  /// SIGTERM now, SIGKILL after the spec's grace.
  public func terminate() { child.terminate() }

  /// Waits for the end.
  public func wait() async -> ProcessResult {
    await withCheckedContinuation { cont in
      let done: ProcessResult? = state.withLock { s in
        if let r = s.result { return r }
        s.waiters.append(cont)
        return nil
      }
      if let done { cont.resume(returning: done) }
    }
  }

  func finish(_ r: ProcessResult) {
    linesCont.finish()
    let waiters = state.withLock { s in
      s.result = r
      defer { s.waiters = [] }
      return s.waiters
    }
    for w in waiters { w.resume(returning: r) }
  }
}
