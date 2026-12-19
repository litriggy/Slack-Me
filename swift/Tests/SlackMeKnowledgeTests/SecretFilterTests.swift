// The knowledge notes keep nothing secret-looking: one filter (Egress.looksSecret) for the note copies and owner memory.
import SlackMeKit
import SlackMeKnowledge
import SlackMeTesting
import Testing

@Suite("knowledge: secret filter")
struct SecretFilterTests {
  @Test("a project note is copied unless it holds a secret marker: what either old filter dropped, and the new shapes")
  func noteCopies() {
    func note(_ body: String) -> String { "---\ntype: project\n---\n\(body)\n" }
    #expect(HistoryExportText.keepNote(note("배포 순서: staging 먼저"), terms: []))
    #expect(!HistoryExportText.keepNote("---\ntype: user\n---\n배포 순서\n", terms: []), "only project notes")
    let dropped = [
      "토큰은 " + "gh" + "o_" + "로 시작", "지갑 mnemonic 백업 위치", "private_key = 0x" + String(repeating: "c", count: 64), FakeSecrets.aws,
      FakeSecrets.pemHeader("RSA PRIVATE KEY"), "xa" + "pp-" + "레벨 토큰",
    ]
    for d in dropped { #expect(!HistoryExportText.keepNote(note(d), terms: []), "\(d.prefix(9))") }
  }
}
