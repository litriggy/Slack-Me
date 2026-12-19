// The Slack Web API over HTTPS with the owner's user token (xoxp-, SLACK_USER_TOKEN in DATA_ROOT/.env, never in any
// child env: ChildEnvs.connector strips SLACK_*). Every call is a POST with `Authorization: Bearer <token>`; reads
// send form fields, chat.postMessage a JSON body. A 429 waits Retry-After seconds and retries (the request was
// refused, so even a post is safe to repeat), at most `maxTotalWait` seconds per call in all (a poll tick must not stall
// for minutes; past it the call fails as ratelimited). Tests hand in a URLSession whose only protocol class is a stub: it never
// reaches Slack. The token never appears in an error, a log line or a thrown message.
import Foundation
import SlackMeKit

public final class SlackWebAPI: Sendable {
  /// `ok: false` from Slack, or an HTTP failure. The message names the method and Slack's error code only.
  public struct APIError: JSErrorConvertible, CustomStringConvertible, Equatable {
    public let method: String
    /// Slack's `error` ("channel_not_found", "ratelimited", …) or "http_<status>".
    public let error: String
    public init(method: String, error: String) {
      self.method = method
      self.error = error
    }
    public var jsName: String { "Error" }
    public var jsMessage: String { "Slack \(method) 실패: \(error)" }
    public var description: String { jsMessage }
  }

  /// auth.test: whose token this is and the workspace URL ("https://example.slack.com/").
  public struct Auth: Sendable, Equatable {
    public var userId: String
    public var teamId: String
    public var url: String
  }

  public static let defaultBase = "https://slack.com/api/"
  /// The longest single Retry-After wait honoured (Slack asks for up to a minute on Tier 2).
  public static let maxRetryAfter = 300
  /// The most one call waits on 429s in all, in seconds.
  public static let maxTotalWait = 90

  private let token: String
  private let session: URLSession
  private let base: String
  private let maxRetries: Int
  private let maxTotalWait: Int
  private let sleep: @Sendable (Duration) async throws -> Void

  public init(
    token: String, session: URLSession = URLSession(configuration: .ephemeral), baseURL: String = SlackWebAPI.defaultBase, maxRetries: Int = 5,
    maxTotalWait: Int = SlackWebAPI.maxTotalWait, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.token = token
    self.session = session
    base = baseURL
    self.maxRetries = maxRetries
    self.maxTotalWait = maxTotalWait
    self.sleep = sleep
  }

  /// application/x-www-form-urlencoded (RFC 3986 unreserved characters kept, everything else percent-encoded).
  static func formEncode(_ fields: [(String, String)]) -> String {
    var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)...Unicode.Scalar(127)))
    allowed.insert(charactersIn: "-._~")
    func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
    return fields.map { "\(enc($0.0))=\(enc($0.1))" }.joined(separator: "&")
  }

  /// One Web API method → the response object (ok: true). `form` for reads, `json` for chat.postMessage.
  public func call(_ method: String, form: [(String, String)] = [], json: JSONValue? = nil) async throws -> JSObject {
    guard let url = URL(string: base + method) else { throw APIError(method: method, error: "bad_url") }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    if let json {
      req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
      req.httpBody = Data(JSONWriter.stringify(json).utf8)
    } else {
      req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
      req.httpBody = Data(Self.formEncode(form).utf8)
    }
    var attempt = 0
    var waited = 0
    while true {
      let (data, response) = try await session.data(for: req)
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      if status == 429 {
        attempt += 1
        let header = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After") ?? ""
        let wait = min(max(Int(jsTrim(header)) ?? 1, 1), Self.maxRetryAfter)
        if attempt > maxRetries || waited + wait > maxTotalWait {
          Log.write("slack", "\(method) 429: 더 기다리지 않음 (\(attempt - 1)번 다시 시도, \(waited)초 기다림)")
          throw APIError(method: method, error: "ratelimited")
        }
        waited += wait
        Log.write("slack", "\(method) 429: \(wait)초 뒤 다시 시도 (\(attempt)/\(maxRetries))")
        try await sleep(.seconds(wait))
        continue
      }
      guard (200..<300).contains(status) else { throw APIError(method: method, error: "http_\(status)") }
      guard let v = try? JSONParser.parse(utf8: Array(data)), case let .object(o) = v else { throw APIError(method: method, error: "invalid_json") }
      if o["ok"] != .bool(true) { throw APIError(method: method, error: o["error"]?.stringValue ?? "unknown_error") }
      return o
    }
  }

  /// auth.test.
  public func authTest() async throws -> Auth {
    let o = try await call("auth.test")
    return Auth(userId: o["user_id"]?.stringValue ?? "", teamId: o["team_id"]?.stringValue ?? "", url: o["url"]?.stringValue ?? "")
  }
}
