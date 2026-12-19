// signal.ts: the loopback-only receiver for the notification watcher (the macOS app). The watcher says "a Slack
// notification just arrived" (ids and timestamps only, never text), so the poll loop can check right away instead of
// waiting out its backoff. It trusts the poke only enough to wake the loop: the next tick still goes through the
// channel allowlist, the scope gate and the output gate.
import Foundation
import Network
import SlackMeKit

/// Where a notified message is (signal.ts SignalRef). Every field is validated (ids and timestamps only).
public struct SignalRef: Sendable, Equatable {
  public var channel: String?
  /// The notified message.
  public var ts: String?
  public var threadTs: String?
  public var user: String?
  public init(channel: String? = nil, ts: String? = nil, threadTs: String? = nil, user: String? = nil) {
    self.channel = channel
    self.ts = ts
    self.threadTs = threadTs
    self.user = user
  }
  /// As JSON.stringify prints the TS object (undefined fields left out).
  public var json: JSONValue {
    var o = JSObject()
    if let channel { o["channel"] = .string(channel) }
    if let ts { o["ts"] = .string(ts) }
    if let threadTs { o["threadTs"] = .string(threadTs) }
    if let user { o["user"] = .string(user) }
    return .object(o)
  }
}

public enum Signal {
  private static let channelRe = JSRegex("^[CDG][A-Z0-9]{6,}$")
  private static let tsRe = JSRegex(#"^\d{9,11}\.\d{1,6}$"#)
  private static let userRe = JSRegex("^[UW][A-Z0-9]{6,}$")

  /// parseSignal: the watcher's body, ids and timestamps only (Slack logs the text as [REDACTED]). Not JSON → nothing.
  /// TS throws on the body `null` (a TypeError after the 204 that would crash the bot); Swift reads it as nothing.
  public static func parse(_ body: String) -> SignalRef {
    guard let v = try? JSONParser.parse(body.isEmpty ? "{}" : body), case let .object(o) = v else { return SignalRef() }
    func pick(_ k: String, _ re: JSRegex) -> String? {
      guard case let .string(s)? = o[k], re.test(s) else { return nil }
      return s
    }
    return SignalRef(channel: pick("channel", channelRe), ts: pick("ts", tsRe), threadTs: pick("thread_ts", tsRe), user: pick("user", userRe))
  }

  /// state/signal-auth.json.
  public static func authFile(stateDir: String) -> String { JSPath.join(stateDir, "signal-auth.json") }
}

/// startSignalServer: HTTP on 127.0.0.1, an ephemeral port, `POST /signal` with the `x-signal-token` from
/// state/signal-auth.json (`{"port":…,"token":…}`, 0600, written once listening). 404 for anything else or a
/// non-loopback peer, 403 for a wrong token, 204 for a signal — then `onSignal` with the parsed body.
public final class SignalServer: @unchecked Sendable {
  public let port: Int
  public let token: String
  public let authPath: String
  private let listener: NWListener
  private let queue: DispatchQueue

  /// Requests larger than this are cut off (the watcher sends ~150 bytes).
  static let maxHeaderBytes = 16 * 1024
  static let maxBodyKept = 4096
  static let connectionTimeout: DispatchTimeInterval = .seconds(30)

  private init(port: Int, token: String, authPath: String, listener: NWListener, queue: DispatchQueue) {
    self.port = port
    self.token = token
    self.authPath = authPath
    self.listener = listener
    self.queue = queue
  }

  /// Listens, writes signal-auth.json and logs the TS line. `onSignal` runs on the server's own queue: hop to the bot's
  /// actor there.
  public static func start(stateDir: String, log: CoreLog = .standard, onSignal: @escaping @Sendable (SignalRef) -> Void) async throws -> SignalServer {
    var bytes = [UInt8](repeating: 0, count: 24)
    var rng = SystemRandomNumberGenerator()
    for i in bytes.indices { bytes[i] = UInt8.random(in: .min ... .max, using: &rng) }
    let token = bytes.map { jsPadStart(String($0, radix: 16), 2, "0") }.joined()
    let queue = DispatchQueue(label: "slackme.signal")
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
    params.acceptLocalOnly = true
    let listener = try NWListener(using: params)
    let state = ListenerStart()
    let port: Int = try await withCheckedThrowingContinuation { cont in
      state.cont = cont
      listener.stateUpdateHandler = { s in
        switch s {
        case .ready: state.finish(.success(Int(listener.port?.rawValue ?? 0)))
        case let .failed(e): state.finish(.failure(e))
        case .cancelled: state.finish(.failure(BotError("signal server cancelled")))
        default: break
        }
      }
      listener.newConnectionHandler = { conn in
        SignalConnection(conn, queue: queue, token: token, onSignal: onSignal).start()
      }
      listener.start(queue: queue)
    }
    let authPath = Signal.authFile(stateDir: stateDir)
    do {
      try FS.mkdirp(stateDir, mode: 0o700)
      try FS.writeFile(authPath, JSONWriter.stringify(["port": .number(Double(port)), "token": .string(token)]), mode: 0o600)
    } catch {
      listener.cancel()
      throw error
    }
    log.write("signal", "알림 감시 앱의 신호 수신 대기 중 (127.0.0.1:\(port))")
    return SignalServer(port: port, token: token, authPath: authPath, listener: listener, queue: queue)
  }

  /// Stops listening and removes signal-auth.json.
  public func stop() {
    listener.cancel()
    FS.rm(authPath)
  }
}

/// Resumes the start continuation once.
private final class ListenerStart: @unchecked Sendable {
  var cont: CheckedContinuation<Int, any Error>?
  private let lock = NSLock()
  func finish(_ r: Result<Int, any Error>) {
    lock.lock()
    let c = cont
    cont = nil
    lock.unlock()
    c?.resume(with: r)
  }
}

/// One HTTP/1.1 request on its own connection (everything runs on the server's serial queue).
private final class SignalConnection: @unchecked Sendable {
  private let conn: NWConnection
  private let queue: DispatchQueue
  private let token: String
  private let onSignal: @Sendable (SignalRef) -> Void
  private var buffer: [UInt8] = []
  private var head: Head?
  private var body: [UInt8] = []
  private var bodySeen = 0
  private var done = false

  struct Head {
    var method: String
    var target: String
    var headers: [(name: String, value: String)]
    var bodyStart: Int
    func header(_ name: String) -> String? {
      let values = headers.filter { $0.name == name }.map(\.value)
      return values.isEmpty ? nil : values.joined(separator: ", ")
    }
  }

  init(_ conn: NWConnection, queue: DispatchQueue, token: String, onSignal: @escaping @Sendable (SignalRef) -> Void) {
    self.conn = conn
    self.queue = queue
    self.token = token
    self.onSignal = onSignal
  }

  func start() {
    conn.start(queue: queue)
    queue.asyncAfter(deadline: .now() + SignalServer.connectionTimeout) { [self] in finish(nil) }
    receive()
  }

  private func receive() {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
      if done { return }
      if let data { take(Array(data)) }
      if done { return }
      if isComplete || error != nil {
        // The peer stopped sending: a complete chunked/sized body would have finished above.
        if let head, head.header("content-length") == nil, head.header("transfer-encoding") == nil { complete() } else { finish(nil) }
        return
      }
      receive()
    }
  }

  private func take(_ bytes: [UInt8]) {
    if head == nil {
      buffer += bytes
      guard let end = Self.headerEnd(buffer) else {
        if buffer.count > SignalServer.maxHeaderBytes { finish(nil) }
        return
      }
      guard let h = Self.parseHead(Array(buffer[..<end]), bodyStart: end + 4) else { return finish(Self.status(400, "Bad Request")) }
      head = h
      // Order as signal.ts: wrong method/path/peer → 404, then a wrong token → 403.
      if h.method != "POST" || h.target != "/signal" || !isLoopbackPeer() { return finish(Self.status(404, "Not Found")) }
      if h.header("x-signal-token") != token { return finish(Self.status(403, "Forbidden")) }
      let rest = Array(buffer[h.bodyStart...])
      buffer = []
      feedBody(rest)
    } else {
      feedBody(bytes)
    }
  }

  // Body framing: Content-Length, or chunked; neither means no body.
  private var chunked: [UInt8] = []
  private func feedBody(_ bytes: [UInt8]) {
    guard let head else { return }
    if let te = head.header("transfer-encoding"), jsIncludes(jsToLowerCase(te), "chunked") {
      chunked += bytes
      guard let decoded = Self.dechunk(chunked) else {
        if chunked.count > 1 << 20 { finish(nil) }
        return
      }
      keep(decoded)
      return complete()
    }
    let length = Int(jsTrim(head.header("content-length") ?? "0")) ?? 0
    if length <= 0 { return complete() }
    let need = length - bodySeen
    let part = Array(bytes.prefix(max(0, need)))
    bodySeen += part.count
    keep(part)
    if bodySeen >= length { complete() }
  }

  private func keep(_ bytes: [UInt8]) {
    if body.count < SignalServer.maxBodyKept { body += bytes.prefix(SignalServer.maxBodyKept - body.count) }
  }

  private func complete() {
    if done { return }
    let text = String(decoding: body, as: UTF8.self)
    finish(Self.status(204, "No Content"))
    onSignal(Signal.parse(text))
  }

  /// Sends the response (if any) and closes.
  private func finish(_ response: [UInt8]?) {
    if done { return }
    done = true
    guard let response else { return conn.cancel() }
    conn.send(content: Data(response), completion: .contentProcessed { [conn] _ in conn.cancel() })
  }

  private func isLoopbackPeer() -> Bool {
    guard case let .hostPort(host, _) = conn.endpoint else { return false }
    switch host {
    case let .ipv4(a): return a.rawValue == Data([127, 0, 0, 1])
    case let .ipv6(a): return a.rawValue == Data([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 127, 0, 0, 1])
    default: return false
    }
  }

  static func status(_ code: Int, _ reason: String) -> [UInt8] {
    Array("HTTP/1.1 \(code) \(reason)\r\n\(code == 204 ? "" : "Content-Length: 0\r\n")Connection: close\r\n\r\n".utf8)
  }

  static func headerEnd(_ b: [UInt8]) -> Int? {
    guard b.count >= 4 else { return nil }
    for i in 0...(b.count - 4) where b[i] == 13 && b[i + 1] == 10 && b[i + 2] == 13 && b[i + 3] == 10 { return i }
    return nil
  }

  static func parseHead(_ b: [UInt8], bodyStart: Int) -> Head? {
    let lines = jsSplit(String(decoding: b, as: UTF8.self), "\r\n")
    let start = jsSplit(lines[0], " ")
    guard start.count == 3 else { return nil }
    var headers: [(String, String)] = []
    for line in lines.dropFirst() where !line.isEmpty {
      let i = jsIndexOf(line, ":")
      guard i > 0 else { return nil }
      headers.append((jsToLowerCase(jsTrim(jsSlice(line, 0, i))), jsTrim(jsSlice(line, i + 1))))
    }
    return Head(method: start[0], target: start[1], headers: headers, bodyStart: bodyStart)
  }

  /// The decoded body once the last (zero-size) chunk arrived; nil while incomplete.
  static func dechunk(_ b: [UInt8]) -> [UInt8]? {
    var out: [UInt8] = []
    var i = 0
    while true {
      guard let lineEnd = (i..<max(i, b.count - 1)).first(where: { b[$0] == 13 && b[$0 + 1] == 10 }) else { return nil }
      let sizeText = jsSplit(String(decoding: b[i..<lineEnd], as: UTF8.self), ";")[0]
      guard let size = Int(jsTrim(sizeText), radix: 16) else { return [] }
      i = lineEnd + 2
      if size == 0 { return out }
      guard b.count >= i + size + 2 else { return nil }
      out += b[i..<(i + size)]
      i += size + 2
    }
  }
}
