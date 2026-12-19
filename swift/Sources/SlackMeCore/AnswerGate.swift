// Who may run now, on @BotActor: the answers (answer.maxConcurrent of them at once, one per conversation) and the
// loop's exclusive turns (approvals, the digest), and the pack's actions (one at a time).
import SlackMeKit

/// Up to `limit` answers at once, never two in one conversation, and exclusive turns that wait for every running answer
/// and hold new ones back. First come, first served: an answer passes an earlier one only when that one's conversation
/// is busy, and nothing passes a waiting exclusive turn. With a limit of 1 it is a single lane in arrival order.
@BotActor
final class AnswerGate {
  enum Kind: Equatable {
    case answer(conversation: String)
    case exclusive
  }

  /// A place in line: taken by enqueue (synchronously, so the order is the callers' order), waited on, given up once.
  final class Ticket {
    let kind: Kind
    fileprivate(set) var granted = false
    fileprivate var waiter: CheckedContinuation<Void, Never>?
    fileprivate init(_ kind: Kind) { self.kind = kind }
  }

  let limit: Int
  private var running = 0
  private var exclusiveHeld = false
  private var conversations = Set<String>()
  private var queue: [Ticket] = []

  init(limit: Int) { self.limit = max(1, limit) }

  /// Places in line not yet let through (tests).
  var waiting: Int { queue.count }
  /// Answers running now (tests).
  var answersRunning: Int { running }

  func enqueue(_ kind: Kind) -> Ticket {
    let t = Ticket(kind)
    queue.append(t)
    pump()
    return t
  }

  /// Returns once the ticket's turn has come (at once if it already has).
  func wait(_ t: Ticket) async {
    if t.granted { return }
    await withCheckedContinuation { t.waiter = $0 }
  }

  func release(_ t: Ticket) {
    switch t.kind {
    case let .answer(c):
      running -= 1
      conversations.remove(c)
    case .exclusive:
      exclusiveHeld = false
    }
    pump()
  }

  /// An exclusive turn: waits for every answer before it, then runs fn with no answer running.
  func exclusive<T>(_ fn: () async throws -> T) async rethrows -> T {
    let t = enqueue(.exclusive)
    await wait(t)
    defer { release(t) }
    return try await fn()
  }

  /// Lets through, in order, every place that may run now.
  private func pump() {
    var i = 0
    while i < queue.count {
      switch queue[i].kind {
      case .exclusive:
        guard running == 0, !exclusiveHeld else { return }  // nothing behind it passes
        exclusiveHeld = true
        grant(i)
        return
      case let .answer(c):
        if exclusiveHeld || running >= limit { return }
        if conversations.contains(c) {
          i += 1  // its conversation is busy: a later answer elsewhere may go first
        } else {
          running += 1
          conversations.insert(c)
          grant(i)
        }
      }
    }
  }

  private func grant(_ i: Int) {
    let t = queue.remove(at: i)
    t.granted = true
    t.waiter?.resume()
    t.waiter = nil
  }
}

/// One at a time, in arrival order: waits for its turn, runs fn, then hands the turn to the next waiter.
@BotActor
final class SerialLane {
  private var busy = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  /// How many wait now (tests).
  var waiting: Int { waiters.count }

  func run<T>(_ fn: () async throws -> T) async rethrows -> T {
    if busy {
      await withCheckedContinuation { waiters.append($0) }  // resumed with the lane still marked busy: it is ours
    } else {
      busy = true
    }
    defer {
      if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
    return try await fn()
  }
}
