// The answer gate (answer.maxConcurrent) and the actions' lane, on their own.
@testable import SlackMeCore
import SlackMeKit
import Testing

@Suite("answer gate")
@BotActor
struct AnswerGateTests {
  @Test("up to the limit at once, one per conversation, first come first served; an answer passes only a busy conversation")
  func answers() {
    let g = AnswerGate(limit: 2)
    let a = g.enqueue(.answer(conversation: "c1"))
    let b = g.enqueue(.answer(conversation: "c2"))
    let c = g.enqueue(.answer(conversation: "c1"))  // c1 is busy
    let d = g.enqueue(.answer(conversation: "c3"))  // no slot left
    #expect(a.granted && b.granted && !c.granted && !d.granted)
    #expect(g.answersRunning == 2 && g.waiting == 2)
    g.release(a)  // c1 is free and c came first
    #expect(c.granted && !d.granted)
    g.release(b)
    #expect(d.granted && g.waiting == 0)
    let e = g.enqueue(.answer(conversation: "c1"))  // c (c1) still runs
    let f = g.enqueue(.answer(conversation: "c4"))  // a slot is free: passes e
    #expect(!e.granted && !f.granted, "no slot: c and d run")
    g.release(d)
    #expect(!e.granted && f.granted, "f passes e, whose conversation is busy")
    g.release(c)
    #expect(e.granted)
  }

  @Test("an exclusive turn waits for every running answer and holds back the answers after it")
  func exclusive() {
    let g = AnswerGate(limit: 2)
    let a = g.enqueue(.answer(conversation: "c1"))
    let x = g.enqueue(.exclusive)
    let b = g.enqueue(.answer(conversation: "c2"))
    #expect(a.granted && !x.granted && !b.granted, "b may not pass the waiting exclusive turn")
    g.release(a)
    #expect(x.granted && !b.granted)
    g.release(x)
    #expect(b.granted)
  }

  @Test("limit 1: one at a time in arrival order, as the single lane before")
  func single() {
    let g = AnswerGate(limit: 1)
    let a = g.enqueue(.answer(conversation: "c1"))
    let b = g.enqueue(.answer(conversation: "c2"))
    let x = g.enqueue(.exclusive)
    let c = g.enqueue(.answer(conversation: "c3"))
    #expect(a.granted && !b.granted && !x.granted && !c.granted)
    g.release(a)
    #expect(b.granted && !x.granted)
    g.release(b)
    #expect(x.granted && !c.granted)
    g.release(x)
    #expect(c.granted)
    #expect(AnswerGate(limit: 0).limit == 1, "never under 1")
  }

  @Test("the actions' lane: one at a time, in arrival order")
  func actionsLane() async {
    final class Order: @unchecked Sendable { var items: [String] = [] }
    let lane = SerialLane()
    let order = Order()
    let first = Task { @BotActor in
      await lane.run {
        order.items.append("1 start")
        for _ in 0..<20 { await Task.yield() }
        order.items.append("1 end")
      }
    }
    let second = Task { @BotActor in await lane.run { order.items.append("2") } }
    await first.value
    await second.value
    #expect(order.items == ["1 start", "1 end", "2"])
  }
}
