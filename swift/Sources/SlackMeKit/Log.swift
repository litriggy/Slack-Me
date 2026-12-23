import Foundation
import os

/// The bot log (state.ts `log`): one line `ISO [scope] part part…` per call, written with write(2) straight to stdout.
/// stdout is the log FILE the app opens (O_APPEND), so a buffered stream would hold lines back; one write(2) per line
/// keeps each line whole. The app shows and parses this format — keep it.
///
///     Log.write("posted", "기록 실패 (\(channel)): …")      → 2026-01-15T03:04:05.678Z [posted] 기록 실패 (C1): …
public enum Log {
  private static let state = OSAllocatedUnfairLock<State>(initialState: State())

  private struct State {
    var sink: (@Sendable (String) -> Void)?
    var clock: any Clock = SystemClock()
  }

  /// `ISO [scope]`, then every part, joined by single spaces. A part's line breaks, with the spaces around them,
  /// become one space: one call is always one line (a pretty-printed error used to show only as "[tick] 실패: [").
  public static func format(_ scope: String, _ parts: [String], nowMs: Int) -> String {
    ([jsISOString(nowMs), "[\(scope)]"] + parts.map(oneLine)).joined(separator: " ")
  }

  /// `s` with each line break and the spaces or tabs around it as one space (blank lines dropped).
  public static func oneLine(_ s: String) -> String {
    guard s.contains(where: \.isNewline) else { return s }
    return s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
  }

  /// Writes one log line.
  public static func write(_ scope: String, _ parts: String...) { write(scope, parts) }

  public static func write(_ scope: String, _ parts: [String]) {
    let (sink, clock) = state.withLock { ($0.sink, $0.clock) }
    let line = format(scope, parts, nowMs: clock.nowMs())
    if let sink {
      sink(line)
      return
    }
    writeAll(fd: 1, Array((line + "\n").utf8))
  }

  /// Tests: capture lines instead of writing them (nil restores stdout) and/or use a fake clock.
  public static func redirect(to sink: (@Sendable (String) -> Void)?, clock: (any Clock)? = nil) {
    state.withLock {
      $0.sink = sink
      if let clock { $0.clock = clock } else if sink == nil { $0.clock = SystemClock() }
    }
  }

  /// write(2) until every byte is out (EINTR retried). One call per line when it fits, so lines never interleave.
  public static func writeAll(fd: Int32, _ bytes: [UInt8]) {
    bytes.withUnsafeBytes { buf in
      var off = 0
      while off < buf.count {
        let n = Darwin.write(fd, buf.baseAddress! + off, buf.count - off)
        if n < 0 {
          if errno == EINTR { continue }
          return
        }
        off += n
      }
    }
  }
}
