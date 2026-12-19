// The voice-sample shuffle in owner.ts (voiceSamples): a Lehmer/Park–Miller generator in doubles, then a
// Fisher–Yates pass from the end. Reproduced exactly (every intermediate stays below 2^53, so doubles are exact).
//
//   let x = Math.abs(Math.floor(seed)) % 2147483646 || 1;
//   const rnd = () => (x = (x * 48271) % 2147483647) / 2147483647;
//   for (let i = pool.length - 1; i > 0; i--) { const j = Math.floor(rnd() * (i + 1)); [pool[i], pool[j]] = [pool[j], pool[i]]; }

public struct JSLehmer: Sendable {
  private var x: Double

  public init(seed: Double) {
    let s = abs(seed.rounded(.down)).truncatingRemainder(dividingBy: 2_147_483_646)
    x = (s == 0 || s.isNaN) ? 1 : s
  }

  /// `rnd()`: the next value in (0, 1).
  public mutating func next() -> Double {
    x = (x * 48271).truncatingRemainder(dividingBy: 2_147_483_647)
    return x / 2_147_483_647
  }

  /// The loop above, in place.
  public static func shuffle<T>(_ pool: inout [T], seed: Double) {
    var r = JSLehmer(seed: seed)
    var i = pool.count - 1
    while i > 0 {
      let j = Int((r.next() * Double(i + 1)).rounded(.down))
      pool.swapAt(i, j)
      i -= 1
    }
  }
}
