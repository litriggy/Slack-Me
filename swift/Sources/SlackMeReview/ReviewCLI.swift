import Foundation
import SlackMeKit

// cli.ts review-dry / site-build / site-publish, for `slackme-bot` (Commands+E.swift). The concrete engines come from
// the composition root (Commands+E.swift → SlackMeCore BotAssembly); without them the parts that need one say so and exit 2.

/// What the review commands need from other modules.
public struct ReviewCommandParts: Sendable {
  /// A's ReviewEngine (the stage runs).
  public var engine: (any ReviewEngine)?
  /// A's ReviewPages (the site HTML).
  public var pages: (any ReviewPages)?
  /// A's TextEngine (the site's missing diagrams).
  public var text: (any TextEngine)?
  /// F's pack describe (strip list, secret files, texts, controls).
  public var pack: PackDescription
  /// Wave 2 (review H2): the hook gate's check for the Docs writer and the site publisher (nil: no check).
  public var hookCheck: (@Sendable () async -> HookClearance)?
  public init(
    engine: (any ReviewEngine)? = nil, pages: (any ReviewPages)? = nil, text: (any TextEngine)? = nil, pack: PackDescription = .none,
    hookCheck: (@Sendable () async -> HookClearance)? = nil
  ) {
    self.engine = engine
    self.pages = pages
    self.text = text
    self.pack = pack
    self.hookCheck = hookCheck
  }
}

@BotActor
public enum ReviewCLI {
  /// Lines go to stdout (console.log), errors to stderr.
  public typealias Out = @Sendable (String) -> Void

  /// The running executable, absolute: the hooks run from other dirs (state/docs-writer, review/site), so
  /// slackme-guard must be named by an absolute path (a relative one would block every guarded call).
  public static var currentExecutable: String {
    let exe = Bundle.main.executablePath ?? CommandLine.arguments.first ?? ""
    return JSPath.isAbsolute(exe) ? exe : JSPath.resolve([exe], cwd: JSPath.currentDirectory())
  }

  static func context(_ c: CommandContext, cfg: Config, parts: ReviewCommandParts, executable: String) -> ReviewContext {
    let exe = JSPath.isAbsolute(executable) ? executable : JSPath.resolve([executable], cwd: JSPath.currentDirectory())
    return ReviewContext(
      paths: c.paths, env: c.env, pack: parts.pack, persona: PersonaContext(cfg: cfg, env: c.env, pack: parts.pack),
      guardBinary: HookCommand.binary(besides: exe), home: c.env["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory(),
      hookCheck: parts.hookCheck ?? { HookClearance() })
  }

  /// review-dry <owner/repo> <number> [--saved] [--doc] [--pending-test]: the whole analysis, printing what would be
  /// posted. Posts nothing, except: --doc adds the write-up to config review.doc; --pending-test creates a PENDING
  /// GitHub review (visible only to the gh account) and deletes it; --saved reuses the last saved dry-run result.
  public static func reviewDry(
    _ c: CommandContext, parts: ReviewCommandParts, executable: String = ReviewCLI.currentExecutable, out: Out = { print($0) },
    err: Out = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
  ) async -> Int32 {
    do {
      let args = c.args
      guard args.count >= 2, jsNumber(args[1]) != 0, !jsNumber(args[1]).isNaN else {
        throw BotError("사용법: review-dry <owner/repo> <number> [--saved] [--doc] [--pending-test]")
      }
      let (repo, num, flags) = (args[0], args[1], Array(args.dropFirst(2)))
      let cfg = try ConfigLoader.load(file: c.paths.configFile)
      let ctx = context(c, cfg: cfg, parts: parts, executable: executable)
      let saved = c.paths.state("review-dry-\(jsReplaceFirst(repo, "/", "__"))-\(num).json")
      let now = ctx.nowMs()
      let job = ReviewJob(
        id: "dry\(jsSlice(String(now, radix: 36), -6))", repo: repo, number: Int(jsNumber(num)), requester: "cli", channel: "cli", threadTs: "",
        createdAt: Double(now), status: .running, attempts: 1)
      let github = GitHubPoster(ctx: ctx)
      let r: ReviewResult
      if flags.contains("--saved") {
        r = ReviewResult(json: try JSONParser.parse(try FS.readText(saved)))
      } else {
        r = try await ReviewRunner(ctx: ctx, engine: parts.engine, github: github).run(job, cfg: cfg)
      }
      try FS.writeFile(saved, JSONWriter.stringify(r.json, indent: 2), mode: 0o600)
      out(JSONWriter.stringify(
        [
          "pr": .string(r.pr.url), "head": .string(r.pr.headSha), "stats": r.json["stats"] ?? .null, "approveBlockers": .array(r.approveBlockers.map { .string($0) }),
          "findings": .array(r.findings.map(\.json)), "dropped": r.json["dropped"] ?? .null,
        ], indent: 2))
      let doc = cfg.review.doc
      out("\n=== doc section ===\n\(ReviewWriteups.renderDocSection(repo: repo, number: job.number, r))")
      out("\n=== github plan ===\n\(JSONWriter.stringify(ReviewAnalysis.githubReviewPlan(r, docUrl: doc?.url).json, indent: 2))")
      out("\n=== slack ===\n\(ReviewWriteups.slackSummary(number: job.number, r, docUrl: doc?.url, tail: "(✅ 안내 자리)"))")
      if flags.contains("--doc") {
        guard let doc else { throw BotError("config review.doc 가 없습니다") }
        let ok = try await DocsWriter(ctx: ctx).addToReviewDoc(doc, markdown: ReviewWriteups.renderDocSection(repo: repo, number: job.number, r), cfg: cfg)
        out("\ndoc 추가: \(ok)")
      }
      if flags.contains("--pending-test") {
        var j = job
        j.result = r
        let res = try await github.post(j, docUrl: doc?.url, pending: true)
        out("\nPENDING 리뷰: \(JSONWriter.stringify(res.json))")
        if let id = res.id {
          try await github.deletePending(repo: repo, number: job.number, id: id)
          out("PENDING 리뷰 삭제: \(jsNumberToString(id))")
        }
      }
      return 0
    } catch {
      err(jsMessage(error))
      return 1
    }
  }

  /// site-build: renders the review website from state/reviews.json into review/site/index.html (publishes nothing).
  public static func siteBuild(
    _ c: CommandContext, parts: ReviewCommandParts, executable: String = ReviewCLI.currentExecutable, out: Out = { print($0) },
    err: Out = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
  ) async -> Int32 {
    do {
      let cfg = try ConfigLoader.load(file: c.paths.configFile)
      guard parts.pages != nil else {
        err("site-build: the site renderer is not wired (A's ReviewPages)")
        return 2
      }
      let publisher = SitePublisher(ctx: context(c, cfg: cfg, parts: parts, executable: executable), pages: parts.pages, text: parts.text)
      if let b = try await publisher.buildSite() {
        out("리뷰 \(b.entries)건 → \(publisher.siteFile) (\(jsLength(b.html)) bytes)")
      } else {
        out("차단됨 (로그 확인)")
      }
      return 0
    } catch {
      err(jsMessage(error))
      return 1
    }
  }

  /// site-publish: renders and publishes it to config review.site through the guarded publisher session.
  public static func sitePublish(
    _ c: CommandContext, parts: ReviewCommandParts, executable: String = ReviewCLI.currentExecutable, out: Out = { print($0) },
    err: Out = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
  ) async -> Int32 {
    do {
      let cfg = try ConfigLoader.load(file: c.paths.configFile)
      guard parts.pages != nil else {
        err("site-publish: the site renderer is not wired (A's ReviewPages)")
        return 2
      }
      let publisher = SitePublisher(ctx: context(c, cfg: cfg, parts: parts, executable: executable), pages: parts.pages, text: parts.text)
      out("게시: \(try await publisher.publish(cfg) ?? "실패 (로그 확인)")")
      return 0
    } catch {
      err(jsMessage(error))
      return 1
    }
  }
}
