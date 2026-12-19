// Wave 2: slackme-bot's command line. run/ask/probe never fall back to the code root (Paths.resolve does when no data
// root is named): a binary built inside a checkout would otherwise run on that checkout's live data and take over the
// bot running there. The built binary is checked too (it refuses before reading anything).
import Foundation
@testable import SlackMeCore
import SlackMeTesting
import Testing

@Suite("launch")
struct LaunchTests {
  @Test("--data-root anywhere (once), the command is the first other word, run by default")
  func parse() throws {
    #expect(try LaunchArgs.parse([]) == .init(command: "run", args: [], dataRoot: nil))
    #expect(try LaunchArgs.parse(["run", "--data-root", "/d r"]) == .init(command: "run", args: [], dataRoot: "/d r"))
    #expect(try LaunchArgs.parse(["--data-root=/d", "ask", "질문 하나"]) == .init(command: "ask", args: ["질문 하나"], dataRoot: "/d"))
    #expect(try LaunchArgs.parse(["--data-root", "rel"]) == .init(command: "run", args: [], dataRoot: "rel"))
    #expect(try LaunchArgs.parse(["session-memory", "dry", "t.jsonl", "--data-root", "/d", "/cwd"])
      == .init(command: "session-memory", args: ["dry", "t.jsonl", "/cwd"], dataRoot: "/d"))
    #expect(throws: LaunchArgs.UsageError.self) { try LaunchArgs.parse(["run", "--data-root"]) }
    #expect(throws: LaunchArgs.UsageError.self) { try LaunchArgs.parse(["run", "--data-root="]) }
    #expect(throws: LaunchArgs.UsageError.self) { try LaunchArgs.parse(["run", "--data-root", ""]) }
    #expect(throws: LaunchArgs.UsageError.self) { try LaunchArgs.parse(["--data-root", "/a", "run", "--data-root=/b"]) }
    #expect(LaunchArgs.absolute("rel", cwd: "/x") == "/x/rel")
  }

  @Test("run, ask and probe refuse without an explicit data root; other commands and named roots go ahead")
  func refusal() throws {
    let none: [String: String] = ["PATH": "/usr/bin"]
    for c in ["run", "ask", "probe", "canary"] {
      let p = try LaunchArgs.parse([c])
      let why = try #require(LaunchArgs.refusal(p, processEnv: none, codeRoot: "/code"))
      #expect(why.hasPrefix("slackme-bot \(c): 데이터 폴더를 정해 주세요") && why.contains("(/code)"))
      #expect(LaunchArgs.refusal(p, processEnv: ["SLACKME_DATA_ROOT": ""], codeRoot: "/code") != nil, "empty = unset, as Paths.resolve reads it")
      #expect(LaunchArgs.refusal(p, processEnv: ["SLACKME_DATA_ROOT": "/d"], codeRoot: "/code") == nil)
      #expect(LaunchArgs.refusal(try LaunchArgs.parse([c, "--data-root", "/d"]), processEnv: none, codeRoot: "/code") == nil)
    }
    #expect(LaunchArgs.refusal(try LaunchArgs.parse([]), processEnv: none, codeRoot: "/code") != nil, "no command = run")
    for c in ["doctor", "sync-repos", "history", "help"] {
      #expect(LaunchArgs.refusal(try LaunchArgs.parse([c]), processEnv: none, codeRoot: "/code") == nil)
    }
    // R's note: from an app bundle, every command needs a named data root (the bundle is no place for config or state).
    let bundled = "/Applications/Some App.app/Contents/Resources/bot"
    for c in ["doctor", "sync-repos", "history", "run"] {
      let p = try LaunchArgs.parse([c])
      let why = try #require(LaunchArgs.refusal(p, processEnv: none, codeRoot: bundled), "\(c)")
      #expect(why.hasPrefix("slackme-bot \(c): 데이터 폴더를 정해 주세요") && why.contains("(\(bundled))"))
      #expect(LaunchArgs.refusal(p, processEnv: ["SLACKME_DATA_ROOT": "/d"], codeRoot: bundled) == nil)
      #expect(LaunchArgs.refusal(try LaunchArgs.parse([c, "--data-root=/d"]), processEnv: none, codeRoot: bundled) == nil)
    }
    #expect(!LaunchArgs.inAppBundle("/Users/x/apps.app-notes/bot") && LaunchArgs.inAppBundle("/A.app/Contents"))
  }

  /// The binary `swift build` made, next to this test bundle's products.
  static var builtBot: String? { TestProducts.executable("slackme-bot") }

  @Test("the products dir comes from the test bundle itself (swift-testing lists no .xctest in Bundle.allBundles)")
  func productsDir() {
    #expect(FileManager.default.isExecutableFile(atPath: JSPath.join(TestProducts.dir, "slackme-guard")), "\(TestProducts.dir)")
    #expect(!TestProducts.dir.contains("Xcode") && !TestProducts.dir.contains("/usr/"), "not the test runner's folder")
  }

  @Test("the built slackme-bot refuses run/ask/probe without a data root, before reading or writing anything")
  func builtBinary() async throws {
    guard let bot = Self.builtBot else {
      Issue.record("slackme-bot is not built (swift build first)")
      return
    }
    let root = try TempDataRoot(copyFixture: false)
    defer { root.remove() }
    let cwd = JSPath.join(root.base, "cwd")
    try FS.mkdirp(cwd)
    // SLACKME_CODE_ROOT = an empty folder: nothing to load even if it went on.
    let env = ["PATH": "/usr/bin:/bin", "HOME": root.base, "SLACKME_CODE_ROOT": cwd]
    for args in [["run"], [], ["ask", "x"], ["probe"]] {
      let r = try await ProcessRunner.run(ProcessSpec(bot, args, environment: env, cwd: cwd, timeout: .seconds(30)))
      #expect(r.exitCode == 2, "\(args)")
      #expect(r.stderrText.contains("데이터 폴더를 정해 주세요"), "\(args): \(r.stderrText)")
      #expect(r.stdoutText.isEmpty)
    }
    let bad = try await ProcessRunner.run(ProcessSpec(bot, ["run", "--data-root"], environment: env, cwd: cwd, timeout: .seconds(30)))
    #expect(bad.exitCode == 2 && bad.stderrText.contains("--data-root 뒤에 데이터 폴더가 없어요"))
    #expect(try FS.readdir(cwd).isEmpty, "nothing written where it ran")
    let state = FS.exists(root.paths.stateDir) ? try FS.readdir(root.paths.stateDir) : []
    #expect(state.isEmpty, "nothing written in the state dir")
  }
}
