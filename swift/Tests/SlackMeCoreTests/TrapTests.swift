// Wave 2 trap sweep: JSONValue is ExpressibleByNilLiteral, so `cond ? nil : json` can type-check as JSONValue and give
// `.null` back where nil was meant.
import Foundation
import SlackMeKit
@testable import SlackMeLLM
import SlackMeTesting
import Testing

@Suite("wave-2 traps")
struct TrapTests {
  @Test("a null structured_output is no structured output (claude: --json-schema runs fail, stages carry nil)")
  func nullStructured() async throws {
    let line = #"{"type":"result","subtype":"success","is_error":false,"result":"x","structured_output":null}"#
    let r = try await ProcessRunner.run(ProcessSpec("/usr/bin/printf", ["%s\n", line], environment: ["PATH": "/usr/bin:/bin"], registry: nil))
    #expect(throws: (any Error).self) { try ClaudeBackend.output(r, schema: true, model: "sonnet") }
    #expect(try ClaudeBackend.output(r, schema: false, model: "sonnet").structured == nil)
    let v: JSONValue? = .null
    #expect(v.present == nil && JSONValue?.none.present == nil && JSONValue?.some(1).present == 1)
  }

  @Test("the annotated shapes: a ternary against JSONValue? and an if-expression")
  func annotatedShapes() {
    let empty = ""
    let ternary: JSONValue? = empty.isEmpty ? nil : .string(empty)
    #expect(ternary == nil, "SendPolicy.checkPost's shape")
    let o: JSObject = ["ack": .null]
    let ifExpr: JSONValue? = if case .null? = o["ack"] { nil } else { o["ack"] }
    #expect(ifExpr == nil, "Gates' shape")
  }
}
