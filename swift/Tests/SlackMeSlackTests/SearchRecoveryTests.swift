// A search whose model garbled one item's ts or thread_ts: the value comes from the item's own message link, so one
// bad item no longer fails the whole tick. What the link cannot settle still fails the read (and says what came, as a
// shape only); reads other than search never use the link. Plus the text of a connector run that left no result.
import Foundation
import SlackMeSlack
import SlackMeTesting
import Testing
import os

private let host = "https://example.slack.com/archives/C0FAKECHAN1"
private func link(_ digits: String, thread: String? = nil) -> String {
  "\(host)/p\(digits)" + (thread.map { "?thread_ts=\($0)&cid=C0FAKECHAN1" } ?? "")
}

/// The stub claude's stdout: one JSON result whose text is the model's {"messages": …}.
private func reply(_ messages: [JSONValue]) -> String {
  let result = JSONWriter.stringify(["messages": .array(messages)])
  return JSONWriter.stringify(["type": "result", "subtype": "success", "is_error": false, "result": .string(result)])
}

private final class Lines: Sendable {
  private let lines = OSAllocatedUnfairLock<[String]>(initialState: [])
  func add(_ s: String) { lines.withLock { $0.append(s) } }
  var all: [String] { lines.withLock { $0 } }
}

private func search(_ messages: [JSONValue], _ log: Lines) async throws -> [SlackMessage] {
  let r = try ConnectorRig(responses: [StubResponse(stdout: reply(messages))])
  defer { r.remove() }
  return try await ConnectorReader(setup: r.setup, log: { log.add($0) }).search(channels: ["C0FAKECHAN1"], after: "2026-01-14", dms: false)
}

private let recoveredNote = "모델이 잘못 옮긴 ts·thread_ts를 permalink에서 읽음"

@Suite("search: a garbled ts or thread_ts comes from the item's permalink")
struct SearchRecoveryTests {
  @Test("a ts that is not <digits>.<digits> is read from the item's message link, and the log counts it")
  func tsFromLink() async throws {
    let log = Lines()
    let got = try await search(
      [
        ["ts": "p1700000000000100", "user": "U0FAKEUSER1", "user_name": "Alex", "text": "hi", "permalink": .string(link("1700000000000100"))],
        [
          "ts": "1700000000000300", "thread_ts": "1700000000.000200", "user": "U0FAKEUSER2", "user_name": "Jordan", "text": "re",
          "permalink": .string(link("1700000000000300", thread: "1700000000.000200")),
        ],
        ["ts": "1700000000.000400", "user": "U0FAKEUSER1", "text": "ok", "permalink": .string(link("1700000000000400"))],
      ], log)
    #expect(got.map(\.ts) == ["1700000000.000100", "1700000000.000300", "1700000000.000400"])
    #expect(got.map(\.threadTs) == [nil, "1700000000.000200", nil])
    #expect(got.map(\.channel) == ["C0FAKECHAN1", "C0FAKECHAN1", "C0FAKECHAN1"])
    #expect(log.all == ["검색 결과 2개: \(recoveredNote)"])
  }

  @Test("a garbled thread_ts is read from the item's own link: a reply's thread, or none for a top-level message")
  func threadFromLink() async throws {
    let log = Lines()
    let got = try await search(
      [
        ["ts": "1700000000.000300", "thread_ts": "1700000000-000200", "permalink": .string(link("1700000000000300", thread: "1700000000.000200"))],
        ["ts": "1700000000.000500", "thread_ts": "", "permalink": .string(link("1700000000000500"))],
      ], log)
    #expect(got.map(\.ts) == ["1700000000.000300", "1700000000.000500"])
    #expect(got.map(\.threadTs) == ["1700000000.000200", nil])
    #expect(log.all == ["검색 결과 2개: \(recoveredNote)"])
  }

  @Test("what the link cannot settle still fails the read; the issue shows only the shape of what came")
  func unrecoverable() async throws {
    let log = Lines()
    let e = await #expect(throws: (any Error).self) {
      _ = try await search(
        [
          ["ts": "p1700000000000100", "permalink": ""],
          ["ts": "안녕 Alex 1.2", "user": "U0FAKEUSER1"],
          ["ts": "1700000000.000700", "thread_ts": "x", "permalink": .string(link("1700000000000999"))],  // another message's link
          ["ts": "1700000000.000100", "permalink": .string(link("1700000000000100"))],
        ], log)
    }
    let error = try #require(e)
    #expect(jsName(error) == "ZodError")
    let text = Log.oneLine(jsMessage(error))
    #expect(text.contains(#""path": [ "messages", 0, "ts" ], "message": "Invalid string: must match pattern /^\\d+\\.\\d+$/", "received": "string(17) a9999999999999999", "permalink": "empty""#), "\(text)")
    #expect(text.contains(#""path": [ "messages", 1, "ts" ], "message": "Invalid string: must match pattern /^\\d+\\.\\d+$/", "received": "string(11) aa aaaa 9.9", "permalink": "undefined""#), "\(text)")
    #expect(text.contains(#""path": [ "messages", 2, "thread_ts" ]"#), "\(text)")
    #expect(!text.contains("안녕") && !text.contains("Alex"), "no message text in the log")
    #expect(log.all.isEmpty)
  }

  @Test("other reads never take a ts from a link: a garbled ts still fails readThread, as plain zod issues")
  func otherReadsStayStrict() async throws {
    let r = try ConnectorRig(responses: [StubResponse(stdout: reply([["ts": "p1700000000000100", "permalink": .string(link("1700000000000100"))]]))])
    defer { r.remove() }
    let log = Lines()
    let e = await #expect(throws: (any Error).self) {
      _ = try await ConnectorReader(setup: r.setup, log: { log.add($0) }).readThread(channel: "C0FAKECHAN1", threadTs: "1700000000.000050")
    }
    let error = try #require(e)
    #expect(jsName(error) == "ZodError")
    #expect(!jsMessage(error).contains("received"), "\(jsMessage(error))")
    #expect(log.all.isEmpty)
  }

  @Test("a run with no result says why: a timeout, else the exit or signal; health still files every such text as mcp")
  func noResultText() async throws {
    #expect(ConnectorReader.noResult(output: "", timedOut: true, exitCode: nil, signal: 15) == "시간 초과 (180초)")
    #expect(ConnectorReader.noResult(output: "partial", timedOut: true, exitCode: nil, signal: 15) == "시간 초과 (180초): partial")
    #expect(ConnectorReader.noResult(output: " \n", timedOut: false, exitCode: 0, signal: nil) == "출력 없음 (exit 0)")
    #expect(ConnectorReader.noResult(output: "", timedOut: false, exitCode: nil, signal: 9) == "출력 없음 (signal 9)")
    #expect(ConnectorReader.noResult(output: "oops", timedOut: false, exitCode: 1, signal: nil) == "oops")
    for why in ["", "시간 초과 (180초)", "시간 초과 (180초): partial", "출력 없음 (exit 0)", "출력 없음 (signal 9)"] {
      #expect(classifyError(message: "MCP 호출 실패: " + why, name: "Error", isError: true) == .mcp, "\(why)")
    }
    let r = try ConnectorRig(responses: [StubResponse(stdout: "", exitCode: 3)])
    defer { r.remove() }
    let e = await #expect(throws: (any Error).self) {
      _ = try await ConnectorReader(setup: r.setup).readThread(channel: "C0FAKECHAN1", threadTs: "1700000000.000050")
    }
    #expect(e.map(jsMessage) == "MCP 호출 실패: 출력 없음 (exit 3)")
  }
}
