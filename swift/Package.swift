// swift-tools-version: 6.0
// SlackMe bot in Swift. No dependencies beyond the toolchain and the macOS SDK.
//
// release/build.sh builds the release binaries (swift build -c release, with -file-prefix-map so no build-machine
// path ends up in them).
import PackageDescription

let package = Package(
  name: "SlackMe",
  platforms: [.macOS(.v14)],
  products: [
    .executable(name: "slackme-bot", targets: ["slackme-bot"]),
    .executable(name: "slackme-guard", targets: ["slackme-guard"]),
    .executable(name: "slackme-save", targets: ["slackme-save"]),
  ],
  targets: [
    // Exact JavaScript behaviour (JSON, strings, regex, numbers, dates, dotenv, sha256).
    .target(name: "JSCompat"),
    // Paths, config, state files, logging, processes, persona/prompts, fixed texts, egress, records, contracts.
    // SLACKME_TEST_STATE: only a debug (test) build reads SLACKME_TEST_STATE_DIR (Paths.testStateVariable).
    .target(name: "SlackMeKit", dependencies: ["JSCompat"], swiftSettings: [.define("SLACKME_TEST_STATE", .when(configuration: .debug))]),
    // Send/Docs/Site/ReviewBash policies and the hook command. Never depends on the pack.
    .target(name: "SlackMeGuards", dependencies: ["SlackMeKit"]),
    // The four model CLIs, detection, role routing, MCP translation, child environments.
    .target(name: "SlackMeLLM", dependencies: ["SlackMeKit"]),
    // Slack transports: the claude.ai connector and the Slack Web API.
    .target(name: "SlackMeSlack", dependencies: ["SlackMeGuards", "SlackMeLLM"]),
    // Owner memory, digest, history, chat decisions, session importers, review knowledge, site and tour HTML.
    .target(name: "SlackMeKnowledge", dependencies: ["SlackMeLLM"]),
    // PR review pipeline, worker, GitHub poster, Docs writer, site publisher.
    .target(name: "SlackMeReview", dependencies: ["SlackMeKnowledge", "SlackMeSlack"]),
    // The install's extension, native: LocalPack from config mcpServers + config/wording.json, its MCP client.
    .target(name: "SlackMePack", dependencies: ["SlackMeKit"]),
    // Trigger, scope, route, answer, Core, approvals, repos, signal server, poll loop, takeover.
    .target(
      name: "SlackMeCore",
      dependencies: [
        "SlackMeKit", "SlackMeGuards", "SlackMeLLM", "SlackMeSlack", "SlackMeKnowledge", "SlackMeReview", "SlackMePack",
      ]
    ),
    // Each owner's Commands+<X>.swift imports its own module.
    .executableTarget(
      name: "slackme-bot",
      dependencies: ["SlackMeCore", "SlackMeLLM", "SlackMeSlack", "SlackMeGuards", "SlackMeKnowledge", "SlackMeReview", "SlackMePack"]
    ),
    .executableTarget(name: "slackme-guard", dependencies: ["SlackMeGuards"]),
    .executableTarget(name: "slackme-save", dependencies: ["SlackMeKit", "SlackMePack"]),
    // Fakes and helpers for every test target.
    .target(name: "SlackMeTesting", dependencies: ["SlackMeKit"]),
    // Test support only (never shipped: release/build.sh copies the three binaries above by name): the stub claude and
    // gh of the end-to-end tests and a stub MCP server, so no test needs Node.
    .executableTarget(name: "slackme-test-stub", dependencies: ["SlackMeKit"]),
    // Release tooling, never shipped either: the privacy scan of a release folder (release/build.sh) and of what a push
    // publishes (release/pre-push.sh).
    .executableTarget(name: "slackme-privacy-scan", dependencies: ["SlackMeKit"]),

    // One test target per library; each wave-1 agent owns its own.
    .testTarget(name: "JSCompatTests", dependencies: ["JSCompat", "SlackMeTesting"]),
    .testTarget(name: "SlackMeKitTests", dependencies: ["SlackMeKit", "SlackMeTesting"]),
    .testTarget(name: "SlackMeGuardsTests", dependencies: ["SlackMeGuards", "SlackMeTesting"]),
    .testTarget(name: "SlackMeLLMTests", dependencies: ["SlackMeLLM", "SlackMeTesting"]),
    .testTarget(name: "SlackMeSlackTests", dependencies: ["SlackMeSlack", "SlackMeTesting"]),
    .testTarget(name: "SlackMeKnowledgeTests", dependencies: ["SlackMeKnowledge", "SlackMeTesting"]),
    .testTarget(name: "SlackMeReviewTests", dependencies: ["SlackMeReview", "SlackMeTesting"]),
    .testTarget(name: "SlackMePackTests", dependencies: ["SlackMePack", "SlackMeTesting"]),
    .testTarget(name: "SlackMeCoreTests", dependencies: ["SlackMeCore", "SlackMeTesting"]),
  ]
)
