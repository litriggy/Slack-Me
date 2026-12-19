import Foundation

/// Wall-clock milliseconds since the epoch (TS `Date.now()`). Inject it wherever TS calls Date.now(), so tests can
/// move time (SlackMeTesting.FakeClock).
public protocol Clock: Sendable {
  func nowMs() -> Int
}

public struct SystemClock: Clock {
  public init() {}
  public func nowMs() -> Int { jsDateNow() }
}

extension Clock {
  /// `new Date(now).toISOString()`.
  public func isoNow() -> String { jsISOString(nowMs()) }
}
