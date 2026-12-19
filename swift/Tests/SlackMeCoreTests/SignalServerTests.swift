// Agent C: the signal server on a real loopback port (this test's own server; nothing else is contacted).
import Darwin
import Foundation
import SlackMeCore
import SlackMeTesting
import Testing

/// Collects what the server reports.
private final class Refs: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [SignalRef] = []
  func add(_ r: SignalRef) { lock.withLock { items.append(r) } }
  var all: [SignalRef] { lock.withLock { items } }
  /// Waits (up to 2 s) until `n` arrived.
  func wait(for n: Int) async -> [SignalRef] {
    for _ in 0..<100 where all.count < n { try? await Task.sleep(for: .milliseconds(20)) }
    return all
  }
}

/// One raw HTTP exchange over a plain socket, the request sent in `parts` (a pause between them): the status code.
private func rawRequest(port: Int, _ parts: [String]) async throws -> Int {
  let fd = socket(AF_INET, SOCK_STREAM, 0)
  guard fd >= 0 else { throw BotError("socket") }
  defer { close(fd) }
  var addr = sockaddr_in()
  addr.sin_family = sa_family_t(AF_INET)
  addr.sin_port = in_port_t(UInt16(port).bigEndian)
  addr.sin_addr.s_addr = inet_addr("127.0.0.1")
  let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
  guard ok == 0 else { throw BotError("connect") }
  var tv = timeval(tv_sec: 3, tv_usec: 0)
  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
  for (i, part) in parts.enumerated() {
    if i > 0 { try await Task.sleep(for: .milliseconds(80)) }
    let bytes = Array(part.utf8)
    _ = bytes.withUnsafeBytes { send(fd, $0.baseAddress, bytes.count, 0) }
  }
  var buf = [UInt8](repeating: 0, count: 1024)
  let n = recv(fd, &buf, buf.count, 0)
  guard n > 0 else { throw BotError("no response") }
  let head = String(decoding: buf[0..<n], as: UTF8.self)
  return Int(jsSplit(head, " ")[1]) ?? -1
}

private func post(_ port: Int, path: String = "/signal", method: String = "POST", token: String?, body: String) async throws -> Int {
  var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
  req.httpMethod = method
  if let token { req.setValue(token, forHTTPHeaderField: "X-Signal-Token") }
  req.setValue("application/json", forHTTPHeaderField: "Content-Type")
  if method != "GET" { req.httpBody = Data(body.utf8) }
  req.timeoutInterval = 5
  let (_, resp) = try await URLSession(configuration: .ephemeral).data(for: req)
  return (resp as? HTTPURLResponse)?.statusCode ?? -1
}

@Suite("signal server", .serialized)
struct SignalServerTests {
  @Test("listens on 127.0.0.1, writes signal-auth.json (0600, compact {port,token}) and removes it on stop")
  func authFile() async throws {
    let root = try TempDataRoot(copyFixture: false)
    defer { root.remove() }
    let logs = LogLines()
    let server = try await SignalServer.start(stateDir: root.paths.stateDir, log: logs.log) { _ in }
    let text = try FS.readText(server.authPath)
    #expect(text == "{\"port\":\(server.port),\"token\":\"\(server.token)\"}")
    #expect(try FS.stat(server.authPath).mode & 0o777 == 0o600)
    #expect(server.port > 0 && jsLength(server.token) == 48 && JSRegex("^[0-9a-f]{48}$").test(server.token))
    #expect(logs.lines == ["[signal] 알림 감시 앱의 신호 수신 대기 중 (127.0.0.1:\(server.port))"])
    server.stop()
    #expect(!FS.exists(server.authPath))
  }

  @Test("POST /signal with the token → 204 and the parsed pointer; wrong token → 403; anything else → 404")
  func requests() async throws {
    let root = try TempDataRoot(copyFixture: false)
    defer { root.remove() }
    let refs = Refs()
    let server = try await SignalServer.start(stateDir: root.paths.stateDir, log: LogLines().log) { refs.add($0) }
    defer { server.stop() }
    let body = #"{"channel":"C0FAKECHAN1","ts":"1700000200.000100","thread_ts":"1700000100.000100","user":"U0FAKEUSER1","text":"[REDACTED]"}"#
    #expect(try await post(server.port, token: server.token, body: body) == 204)
    #expect(await refs.wait(for: 1) == [SignalRef(channel: "C0FAKECHAN1", ts: "1700000200.000100", threadTs: "1700000100.000100", user: "U0FAKEUSER1")])
    #expect(try await post(server.port, token: "not-the-token", body: body) == 403)
    #expect(try await post(server.port, token: nil, body: body) == 403)
    #expect(try await post(server.port, path: "/other", token: server.token, body: body) == 404)
    #expect(try await post(server.port, path: "/signal?x=1", token: server.token, body: body) == 404)
    #expect(try await post(server.port, method: "GET", token: server.token, body: "") == 404)
    #expect(try await post(server.port, method: "PUT", token: server.token, body: body) == 404)
    // a body that is not a pointer still gets 204 and reads as nothing (the TS bot crashed on `null`)
    #expect(try await post(server.port, token: server.token, body: "null") == 204)
    #expect(try await post(server.port, token: server.token, body: "") == 204)
    let all = await refs.wait(for: 3)
    #expect(all.count == 3 && all[1] == SignalRef() && all[2] == SignalRef(), "\(all)")
  }

  @Test("a request split across segments, header names in any case, a chunked body")
  func framing() async throws {
    let root = try TempDataRoot(copyFixture: false)
    defer { root.remove() }
    let refs = Refs()
    let server = try await SignalServer.start(stateDir: root.paths.stateDir, log: LogLines().log) { refs.add($0) }
    defer { server.stop() }
    let body = #"{"channel":"D0FAKEDM001","ts":"1700000300.000100"}"#
    let split = try await rawRequest(port: server.port, [
      "POST /signal HTTP/1.1\r\nHost: 127.0.0.1\r\nx-SIGNAL-token: \(server.token)\r\n",
      "Content-Length: \(body.utf8.count)\r\n\r\n" + jsSlice(body, 0, 10),
      jsSlice(body, 10),
    ])
    #expect(split == 204)
    let chunked = try await rawRequest(port: server.port, [
      "POST /signal HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Signal-Token: \(server.token)\r\nTransfer-Encoding: chunked\r\n\r\n",
      "\(String(body.utf8.count - 5, radix: 16))\r\n\(jsSlice(body, 0, jsLength(body) - 5))\r\n5\r\n\(jsSlice(body, -5))\r\n0\r\n\r\n",
    ])
    #expect(chunked == 204)
    #expect(await refs.wait(for: 2) == [SignalRef(channel: "D0FAKEDM001", ts: "1700000300.000100"), SignalRef(channel: "D0FAKEDM001", ts: "1700000300.000100")])
  }
}
