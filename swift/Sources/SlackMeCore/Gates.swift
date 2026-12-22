// scope.ts and route.ts: the two cheap, tool-less model runs before an answer, side by side (Core.respond runs them
// in parallel). The scope gate decides from the question alone and fails CLOSED (off_topic); the router decides how
// much thinking the answer needs and whom the message is for, and fails to deep with no addressee.
import SlackMeKit

/// scope.ts ScopeVerdict.
public enum ScopeVerdict: String, Sendable, CaseIterable {
  case inScope = "in_scope"
  case personal
  case offTopic = "off_topic"
}

public enum Scope {
  /// classifyScope's default model (Core passes none).
  public static let model = "haiku"

  private static let personalWord = JSRegex(#"\bpersonal\b"#)
  private static let offTopicWord = JSRegex(#"\boff_topic\b"#)
  private static let inScopeStart = JSRegex(#"^in_scope\b"#)

  /// parseVerdict: anything unclear is off_topic (fail closed); "personal" anywhere wins.
  public static func parseVerdict(_ raw: String) -> ScopeVerdict {
    let t = jsToLowerCase(jsTrim(raw))
    if personalWord.test(t) { return .personal }
    if offTopicWord.test(t) { return .offTopic }
    if inScopeStart.test(t) || jsStrictEquals(t, "in_scope") { return .inScope }
    return .offTopic
  }

  /// The user prompt: the thread's last 8,000 UTF-16 units.
  public static func userPrompt(_ convo: String) -> String {
    "<slack_thread>\n\(jsSlice(convo, -8000))\n</slack_thread>\nClassify the latest message."
  }

  /// SCOPE_SYSTEM_PROMPT (the rendered scope template) with {APPROVER} filled in (JS replaceAll: `$` patterns apply).
  public static func system(rendered: String, approverName: String) -> String { jsReplaceAll(rendered, "{APPROVER}", approverName) }

  /// classifyScope: one tool-less run, 60 s. A failure is logged and reads as off_topic.
  public static func classify(
    convo: String, approverName: String, renderedSystem: String, model: String = Scope.model, engine: any QuickEngine,
    log: CoreLog
  ) async -> ScopeVerdict {
    do {
      let r = try await engine.run(QuickRequest(prompt: userPrompt(convo), system: system(rendered: renderedSystem, approverName: approverName), model: model, timeoutSec: 60))
      return parseVerdict(r.text)
    } catch {
      // Fail closed, but loudly: an auth/CLI failure must not look like a stream of off-topic verdicts.
      log.write("scope", "분류 실패 → off_topic 처리: \(jsSlice(jsMessage(error), 0, 200))")
      return .offTopic
    }
  }
}

/// The router's verdict: how much thinking the latest message needs, and whom it is for.
public struct Route: Sendable, Equatable {
  public enum Kind: String, Sendable { case quick, deep }
  /// Whom the latest message's question or request is for (CoreText.notForOwner decides what that means per trigger).
  /// `unknown`: the router gave no value it knows, or it failed.
  public enum Addressee: String, Sendable { case owner, other, anyone, unknown }
  public var route: Kind
  public var to: Addressee
  public init(route: Kind, to: Addressee) {
    self.route = route
    self.to = to
  }
  public static let fallback = Route(route: .deep, to: .unknown)
  public var json: JSONValue { ["route": .string(route.rawValue), "to": .string(to.rawValue)] }
}

public enum Router {
  /// parseRoute: the JSON object between the first "{" and the last "}"; anything else is deep, addressee unknown.
  /// "to" is read trimmed and case-blind; any other value is unknown.
  public static func parse(_ raw: String) -> Route {
    let a = jsIndexOf(raw, "{")
    let b = jsLastIndexOf(raw, "}")
    guard let o = try? JSONParser.parse(jsSlice(raw, a, b + 1)) else { return .fallback }
    var to = Route.Addressee.unknown
    if case let .string(t)? = o["to"], let known = Route.Addressee(rawValue: jsTrim(t).lowercased()) { to = known }
    return Route(route: o["route"] == .string("quick") ? .quick : .deep, to: to)
  }

  /// The user prompt: the thread's last 6,000 UTF-16 units. `together`: how many of the same person's messages right
  /// before the latest it goes on from (CoreText.goesOnFrom), routed with it as one.
  public static func userPrompt(_ convo: String, together: Int = 0, ownerName: String = "the owner") -> String {
    let joined = together < 1
      ? ""
      : "The latest message goes on from the same person's \(together == 1 ? "message" : "\(together) messages") right before it: route them together as one message, addressed to \(ownerName) if any of them is.\n"
    return "<slack_thread>\n\(jsSlice(convo, -6000))\n</slack_thread>\n\(joined)Route the latest message."
  }

  /// ROUTE_SYSTEM with {OWNER} filled in.
  public static func system(rendered: String, ownerName: String) -> String { jsReplaceAll(rendered, "{OWNER}", ownerName) }

  /// routeQuestion: one tool-less run, 60 s, with answer.routerModel. A failure is logged and reads as deep, addressee
  /// unknown.
  public static func route(
    convo: String, ownerName: String, renderedSystem: String, model: String, engine: any QuickEngine, log: CoreLog, together: Int = 0
  ) async -> Route {
    do {
      let prompt = userPrompt(convo, together: together, ownerName: ownerName.isEmpty ? "the owner" : ownerName)
      let r = try await engine.run(QuickRequest(prompt: prompt, system: system(rendered: renderedSystem, ownerName: ownerName), model: model, timeoutSec: 60))
      return parse(r.text)
    } catch {
      log.write("route", "분류 실패 → deep: \(jsSlice(jsMessage(error), 0, 160))")
      return .fallback
    }
  }
}

/// Where the core's log lines go: `Log.write` (state.ts log) by default; tests capture them per instance (Log.redirect
/// is process-wide).
public struct CoreLog: Sendable {
  public let sink: @Sendable (_ scope: String, _ parts: [String]) -> Void
  public init(_ sink: @escaping @Sendable (_ scope: String, _ parts: [String]) -> Void) { self.sink = sink }
  public static let standard = CoreLog { Log.write($0, $1) }
  public func write(_ scope: String, _ parts: String...) { sink(scope, parts) }
}
