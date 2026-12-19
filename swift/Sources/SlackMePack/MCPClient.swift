// A minimal MCP client over stdio (newline-delimited JSON-RPC 2.0), for the servers the BOT starts itself: one server
// process per use (ProcessRunner: exactly the given environment, SIGTERM at the deadline then SIGKILL, tracked in the
// child registry so shutdown stops it). A use is: initialize (asking for 2025-06-18; a server answering 2025-03-26 or
// 2024-11-05 is fine too) → notifications/initialized → ONE request (tools/list, or tools/call) → stdin closed → the
// server exits (or is stopped). Server-to-client pings are answered; other server requests get "method not found";
// notifications and stderr are ignored (stderr's last line goes to the log only, never into a reply).
import Foundation
import os
import SlackMeKit

/// How one server is started for one use.
public struct MCPLaunch: Sendable, Equatable {
  /// The mcpServers id (for messages).
  public var server: String
  /// The executable, `~/` already expanded.
  public var command: String
  public var args: [String]
  /// Exactly this environment (nothing inherited).
  public var environment: [String: String]
  public var cwd: String?
  /// The whole use, start to exit.
  public var timeout: Duration
  /// SIGTERM → SIGKILL.
  public var killGrace: Duration

  public init(
    server: String, command: String, args: [String] = [], environment: [String: String], cwd: String? = nil, timeout: Duration,
    killGrace: Duration = .seconds(5)
  ) {
    self.server = server
    self.command = command
    self.args = args
    self.environment = environment
    self.cwd = cwd
    self.timeout = timeout
    self.killGrace = killGrace
  }
}

/// A tool as tools/list describes it.
public struct MCPTool: Sendable, Equatable {
  public var name: String
  /// Its description (nil: none given).
  public var description: String?
  /// The JSON Schema of its arguments (nil: none given).
  public var inputSchema: JSONValue?
  public init(name: String, description: String? = nil, inputSchema: JSONValue? = nil) {
    self.name = name
    self.description = description
    self.inputSchema = inputSchema
  }
}

/// What tools/call returned.
public struct MCPToolResult: Sendable, Equatable {
  /// The tool reports a failure (MCP `isError`).
  public var isError: Bool
  /// The `content` items as given.
  public var content: [JSONValue]
  /// `structuredContent` (nil: none).
  public var structured: JSONValue?

  public init(isError: Bool = false, content: [JSONValue] = [], structured: JSONValue? = nil) {
    self.isError = isError
    self.content = content
    self.structured = structured
  }

  /// The text items, in order.
  public var texts: [String] { content.compactMap { $0["type"] == .string("text") ? $0["text"]?.stringValue : nil } }

  /// Every non-empty text line, trimmed, in order.
  public var lines: [String] {
    texts.flatMap { jsSplit($0, "\n") }.map(jsTrim).filter { !$0.isEmpty }
  }
}

/// Why a use failed, and whether the request itself may have been carried out.
public enum MCPFailure: JSErrorConvertible, CustomStringConvertible, Equatable {
  /// The server could not be started: nothing ran.
  case spawn(server: String, reason: String)
  /// The server ended, timed out or refused before the request was sent: it never saw the request.
  case beforeRequest(server: String, reason: String)
  /// The server answered the request with a JSON-RPC error: it says it did not do it.
  case rpcError(server: String, code: Int, message: String)
  /// The request was sent and no usable answer came (timeout, exit, an unreadable reply): its outcome is unknown.
  case afterRequest(server: String, reason: String)

  public var jsName: String { "Error" }
  public var jsMessage: String {
    switch self {
    case let .spawn(s, r): "\(s) 서버를 시작하지 못했어요 (\(r))"
    case let .beforeRequest(s, r): "\(s) 서버와 연결하지 못했어요 (\(r))"
    case let .rpcError(s, c, m): "\(s) 서버가 요청을 거절했어요 (\(c): \(jsSlice(m, 0, 200)))"
    case let .afterRequest(s, r): "\(s) 서버의 응답을 받지 못했어요 (\(r))"
    }
  }
  public var description: String { jsMessage }
  /// The request may have been carried out.
  public var outcomeUnknown: Bool { if case .afterRequest = self { true } else { false } }
}

public enum MCPClient {
  /// The version asked for in initialize.
  public static let protocolVersion = "2025-06-18"
  /// The versions a server may answer with.
  public static let supportedVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
  /// How long a server gets to exit after its stdin closes before it is stopped.
  static let exitGrace: Duration = .seconds(2)

  /// tools/list (every page).
  public static func listTools(_ launch: MCPLaunch, log: @escaping @Sendable (String) -> Void = { Log.write("pack", $0) }) async throws -> [MCPTool] {
    try await use(launch, log: log) { s in
      var tools: [MCPTool] = []
      var cursor: String?
      for _ in 0..<50 {
        var params = JSObject()
        if let cursor { params["cursor"] = .string(cursor) }
        let result = try await s.request("tools/list", params)
        guard let list = result["tools"]?.arrayValue else { throw MCPFailure.afterRequest(server: launch.server, reason: "tools/list 응답에 tools가 없음") }
        for t in list {
          guard let name = t["name"]?.stringValue else { continue }
          tools.append(MCPTool(name: name, description: t["description"]?.stringValue, inputSchema: t["inputSchema"].present))
        }
        guard let next = result["nextCursor"]?.stringValue, !next.isEmpty else { break }
        cursor = next
      }
      return tools
    }
  }

  /// tools/call. A failure after the request went out is `.afterRequest` (the tool may have run).
  public static func callTool(
    _ launch: MCPLaunch, name: String, arguments: JSObject, log: @escaping @Sendable (String) -> Void = { Log.write("pack", $0) }
  ) async throws -> MCPToolResult {
    try await use(launch, log: log) { s in
      let result = try await s.request("tools/call", ["name": .string(name), "arguments": .object(arguments)])
      guard case .object = result else { throw MCPFailure.afterRequest(server: launch.server, reason: "tools/call 응답을 읽지 못함") }
      let content = result["content"]?.arrayValue ?? []
      return MCPToolResult(isError: result["isError"] == .bool(true), content: content, structured: result["structuredContent"].present)
    }
  }

  // MARK: one use

  /// Starts the server, initializes, runs `body`, then closes stdin and lets the server go (stopping it if it stays).
  static func use<T: Sendable>(_ launch: MCPLaunch, log: @escaping @Sendable (String) -> Void, _ body: (Session) async throws -> T) async throws -> T {
    let rp: RunningProcess
    do {
      rp = try ProcessRunner.start(ProcessSpec(
        launch.command, launch.args, environment: launch.environment, cwd: launch.cwd, timeout: launch.timeout, killGrace: launch.killGrace,
        stdoutLimit: 0, stderrLimit: 0))
    } catch {
      throw MCPFailure.spawn(server: launch.server, reason: jsMessage(error))
    }
    let s = Session(rp, launch: launch)
    do {
      try await s.initialize()
      let out = try await body(s)
      await s.finish()
      return out
    } catch let f as MCPFailure {
      let r = await s.stop()
      log("\(launch.server): \(f.jsMessage)\(r.timedOut ? " · 시간 초과" : "")\(s.stderrTail.map { " · stderr: \(jsSlice($0, 0, 200))" } ?? "")")
      throw f
    } catch {
      _ = await s.stop()
      throw error
    }
  }

  /// One running server and its stdout lines.
  final class Session {
    let rp: RunningProcess
    let launch: MCPLaunch
    private var lines: AsyncStream<(fd: Int32, line: String)>.Iterator
    private var nextId = 1
    private(set) var stderrTail: String?

    init(_ rp: RunningProcess, launch: MCPLaunch) {
      self.rp = rp
      self.launch = launch
      lines = rp.lines.makeAsyncIterator()
    }

    func send(_ v: JSONValue) { rp.write(JSONWriter.stringify(v) + "\n") }

    func initialize() async throws {
      let result: JSONValue
      do {
        result = try await call("initialize", [
          "protocolVersion": .string(MCPClient.protocolVersion), "capabilities": [:],
          "clientInfo": ["name": "slackme", "version": "1"],
        ])
      } catch let MCPFailure.afterRequest(server, reason) {
        throw MCPFailure.beforeRequest(server: server, reason: reason)
      } catch let MCPFailure.rpcError(server, code, message) {
        throw MCPFailure.beforeRequest(server: server, reason: "initialize 거절 \(code): \(jsSlice(message, 0, 120))")
      }
      let v = result["protocolVersion"]?.stringValue ?? ""
      guard MCPClient.supportedVersions.contains(v) else {
        throw MCPFailure.beforeRequest(server: launch.server, reason: "지원하지 않는 MCP 프로토콜 버전 \(v.isEmpty ? "(없음)" : v)")
      }
      send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    /// The use's request: once it is written, a missing answer means the outcome is unknown (`.afterRequest`).
    func request(_ method: String, _ params: JSObject) async throws -> JSONValue {
      try await call(method, params)
    }

    /// One request and its reply. initialize() turns its `.afterRequest` into `.beforeRequest`.
    private func call(_ method: String, _ params: JSObject) async throws -> JSONValue {
      let id = nextId
      nextId += 1
      send(["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": .object(params)])
      guard let reply = await response(id) else {
        let r = await rp.wait()
        let why = r.timedOut
          ? "\(seconds(launch.timeout))초 안에 답이 없음"
          : "서버가 답 없이 끝남 (\(r.exitCode.map { "exit \($0)" } ?? r.signal.map { "signal \($0)" } ?? "?"))"
        throw MCPFailure.afterRequest(server: launch.server, reason: why)
      }
      if let e = reply["error"].present {
        throw MCPFailure.rpcError(server: launch.server, code: Int(e["code"]?.numberValue ?? 0), message: e["message"]?.stringValue ?? JSONWriter.stringify(e))
      }
      guard let result = reply["result"].present else { throw MCPFailure.afterRequest(server: launch.server, reason: "\(method) 응답에 result가 없음") }
      return result
    }

    /// stdout lines until the reply to `id` (nil: the stream ended first).
    private func response(_ id: Int) async -> JSONValue? {
      while let (fd, line) = await lines.next() {
        if fd == 2 {
          let t = jsTrim(line)
          if !t.isEmpty { stderrTail = t }
          continue
        }
        guard fd == 1, let msg = try? JSONParser.parse(line), case .object = msg else { continue }
        let method = msg["method"]?.stringValue
        if let method, let rid = msg["id"].present {
          // A request from the server: answer pings, refuse the rest.
          if method == "ping" {
            send(["jsonrpc": "2.0", "id": rid, "result": [:]])
          } else {
            send(["jsonrpc": "2.0", "id": rid, "error": ["code": -32601, "message": "Method not found"]])
          }
          continue
        }
        if method != nil { continue }  // a notification
        if msg["id"] == .number(Double(id)) { return msg }
      }
      return nil
    }

    /// Done: stdin closed, a short wait for the server to exit, then SIGTERM (SIGKILL after the grace).
    func finish() async {
      rp.closeStdin()
      let rp = rp
      let ended = OSAllocatedUnfairLock(initialState: false)
      let stopper = Task {
        try? await Task.sleep(for: MCPClient.exitGrace)
        if !ended.withLock({ $0 }) { rp.terminate() }
      }
      _ = await rp.wait()
      ended.withLock { $0 = true }
      stopper.cancel()
    }

    /// Stops it now and waits for the end.
    func stop() async -> ProcessResult {
      rp.closeStdin()
      rp.terminate()
      return await rp.wait()
    }
  }
}

/// Seconds for messages ("300", "0.5").
func seconds(_ d: Duration) -> String {
  let c = d.components
  return jsNumberToString(Double(c.seconds) + Double(c.attoseconds) / 1e18)
}
