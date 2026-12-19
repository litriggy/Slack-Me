// The one secret table (Egress): every shape is redacted from posts and refused where nothing may leave, private key
// blocks go whole, the bot's own secret values go whole (trimmed), and the knowledge filters keep their stricter reach.
// Every credential-shaped value is built at run time (FakeSecrets).
import SlackMeKit
import SlackMeTesting
import Testing

/// A small seeded generator, so the mixed inputs are the same on every run.
private struct SplitMix {
  var state: UInt64
  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }
  mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
}

@Suite("egress: one secret table")
struct EgressTests {
  @Test("every shape is redacted, even inside a word or after Korean text, and refused as a word of its own")
  func shapes() {
    for t in FakeSecrets.all {
      let name = String(t.prefix(7))
      #expect(Egress.redact("키 \(t) 끝") == "키 [redacted] 끝", "\(name)")
      #expect(Egress.redact("_\(t)") == "_[redacted]", "inside a word: \(name)")
      #expect(Egress.redact("한국어\(t)") == "한국어[redacted]", "\(name)")
      #expect(Egress.problem("a \(t)", secrets: [], privateTerms: []) == "token-pattern", "\(name)")
      #expect(Egress.redacting("a \(t)").found == ["token-pattern"], "\(name)")
    }
    // One character under a floor is no shape.
    for t in [FakeSecrets.anthropic, FakeSecrets.github("o"), FakeSecrets.githubPat, FakeSecrets.aws] {
      let short = String(t.dropLast())
      #expect(Egress.redact(short) == short && Egress.problem(short, secrets: [], privateTerms: []) == nil, "\(short.prefix(7))")
    }
    // Refusal needs a word start; redaction does not (removing too much costs nothing).
    #expect(Egress.problem("x\(FakeSecrets.aws)", secrets: [], privateTerms: []) == nil)
    #expect(Egress.redact("x\(FakeSecrets.aws)") == "x[redacted]")
  }

  @Test("a private key block goes whole: through its END line, or to the end of the text without one; PGP blocks too")
  func privateKeyBlocks() {
    let rsa = "\(FakeSecrets.pemHeader("RSA PRIVATE KEY"))\nMIIEFAKE\(String(repeating: "x", count: 40))\n\(FakeSecrets.pemFooter("RSA PRIVATE KEY"))"
    #expect(Egress.redact("앞\n\(rsa)\n뒤") == "앞\n[redacted]\n뒤")
    #expect(Egress.redact("\(rsa) 가운데 \(rsa)") == "[redacted] 가운데 [redacted]", "each block to its own END")
    let cut = "앞 \(FakeSecrets.pemHeader("OPENSSH PRIVATE KEY"))\nb3BlbnNzaC1FAKE\nmore lines"
    #expect(Egress.redacting(cut).text == "앞 [redacted]")
    #expect(Egress.redacting(cut).found == ["pem-private-key"])
    let pgp = "\(FakeSecrets.pemHeader("PGP PRIVATE KEY BLOCK"))\nlQOYBFAKE\n\(FakeSecrets.pemFooter("PGP PRIVATE KEY BLOCK"))"
    #expect(Egress.redact("\(pgp) 뒤") == "[redacted] 뒤")
    #expect(Egress.problem(FakeSecrets.pemHeader("PGP PRIVATE KEY BLOCK"), secrets: [], privateTerms: []) == "pem-private-key")
    #expect(Egress.redact(FakeSecrets.pemHeader("PUBLIC KEY")) == FakeSecrets.pemHeader("PUBLIC KEY"), "a public key stays")
  }

  @Test("the bot's own secret values go whole: trimmed, without 0x, 16+ characters, before a shape inside could split them")
  func knownSecrets() {
    let fileContent = "  FAKEkeyFileValue123456\n"  // what a key file holds, whitespace and all
    #expect(Egress.redact("값 FAKEkeyFileValue123456 끝", secrets: [fileContent]) == "값 [redacted] 끝")
    #expect(Egress.problem("값 FAKEkeyFileValue123456 끝", secrets: [fileContent], privateTerms: []) == "known-secret")
    let wrapped = "FAKEpre-\(FakeSecrets.slack)-FAKEpost"  // a secret with a shape inside
    let r = Egress.redacting("x \(wrapped) y", secrets: [wrapped])
    #expect(r.text == "x [redacted] y" && r.found == ["known-secret"], "whole, not split by the shape inside")
    #expect(Egress.redact("짧은 secret", secrets: ["secret"]) == "짧은 secret", "under 16 characters: no secret")
    #expect(Egress.redacting("둘 다 \(FakeSecrets.github("p")) FAKEkeyFileValue123456", secrets: [fileContent]).found == ["known-secret", "token-pattern"])
  }

  @Test("what redact leaves, problem never refuses: crafted cases and 3000 seeded mixes of shapes, blocks, secrets and text")
  func redactThenProblem() {
    let secrets = [" FAKEsecretValue0123456789 \n", "0x" + String(repeating: "ab", count: 20), "FAKE**q**w*e*r!!t<y&u_i_"]
    let parts =
      FakeSecrets.all + [
        FakeSecrets.pemHeader("EC PRIVATE KEY"), FakeSecrets.pemFooter("EC PRIVATE KEY"), FakeSecrets.pemHeader("PGP PRIVATE KEY BLOCK"),
        "FAKEsecretValue0123456789", String(repeating: "ab", count: 20), "FAKE**q**w*e*r!!t<y&u_i_", "0x",
        "\n", " ", "한국어", "_", "x", "-", "*", "[", "]", "gh", "p_", "xo", "xb-", "AKIA", "sk-ant-", "평범한 문장",
      ]
    var crafted = FakeSecrets.all.map { "_\($0)_" } + ["\(FakeSecrets.slack)\(FakeSecrets.aws)", "\(FakeSecrets.github("s"))\(FakeSecrets.slack)"]
    var rng = SplitMix(state: 0x5EED)
    for _ in 0..<3000 { crafted.append((0..<(1 + rng.below(8))).map { _ in parts[rng.below(parts.count)] }.joined()) }
    var bad: [String] = []
    for x in crafted {
      let r = Egress.redact(x, secrets: secrets)
      if let p = Egress.problem(r, secrets: secrets, privateTerms: []) { bad.append("\(p): \(x.debugDescription) → \(r.debugDescription)") }
    }
    #expect(bad.isEmpty, "\(bad.prefix(5).joined(separator: "\n"))")
  }

  @Test("looksSecret: what either knowledge filter dropped is still dropped (any case, any length), and the new shapes; hashes stay")
  func keepFilter() {
    let markers = [
      "xo" + "xb-", "XO" + "XP-", "xa" + "pp-", "sk" + "-ant-", "gh" + "p_", "gh" + "o_", "GH" + "S_", "github" + "_pat_",
      FakeSecrets.pemHeader("EC PRIVATE KEY"), "my Mnemonic words", "private_key = 0x" + String(repeating: "a", count: 64),
      "privatekey: 0x" + String(repeating: "0", count: 64), FakeSecrets.aws,
    ]
    for m in markers { #expect(Egress.looksSecret("메모 \(m) 끝"), "\(m.prefix(9))") }
    let clean = ["tx 0x" + String(repeating: "ab", count: 32), "sha256 " + String(repeating: "0f", count: 32), "commit 1a2b3c4", "ghost_town", "AKIA short"]
    for c in clean { #expect(!Egress.looksSecret(c), "\(c)") }
  }
}
