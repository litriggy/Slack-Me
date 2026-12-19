// Swift-only checks around the ports: the worker's loop and boot recovery, the store's rollback safety, the stale
// cleanup on a real clone, the publisher's failure reasons (fixture HOME only), the share-link gate, knowledge writes,
// the confinement of the PR checkout, and the CLI. Nothing here contacts anything: no gh, no claude, local git only.
import Foundation
import os
import SlackMeReview
import SlackMeTesting
import Testing

@Suite("review units")
@BotActor
struct ReviewUnitTests {
  @Test("worker: boot recovery (running → queued, posting → failed), the loop runs queued jobs, wake() cuts the idle wait")
  func workerLoop() async throws {
    let h = try Harness()
    let rec = Recorded()
    let store = h.ctx.store
    let a = try h.enqueueOk(h.req(70))
    let b = try h.enqueueOk(h.req(71))
    try store.update(a.id) { $0.status = .running }
    try store.update(b.id) { $0.status = .posting }
    h.worker.impl = WorkerImpl(runReview: { _, _ in fakeResult(1) }, addToReviewDoc: { _, _ in true })
    h.worker.idleWait = .seconds(30)
    h.worker.start(ReviewHost(
      cfg: h.cfg, ownerId: OWNER, shadow: false,
      post: { _, _, text in "1700000000.\(jsPadStart(String(rec.post(text)), 6, "0"))" }, reactions: { _, _ in [] }))
    #expect(store.job(b.id)?.status == .failed)
    #expect(store.job(b.id)?.note == "게시 중 재시작됨 — GitHub에서 확인 필요")
    // the recovered job runs
    try await waitUntil { store.job(a.id)?.approvalMsgTs != nil }
    // a new job while the loop sleeps: wake() starts it long before the 30 s idle wait ends
    guard case let .ok(c) = h.worker.enqueue(h.req(72)) else { Issue.record("declined"); return }
    h.worker.wake()
    try await waitUntil { store.job(c.id)?.approvalMsgTs != nil }
    #expect(h.worker.awaitingCount() == 2)
    h.worker.stop()
  }

  private func waitUntil(_ cond: @BotActor () -> Bool) async throws {
    for _ in 0..<500 {
      if cond() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("timed out waiting")
  }

  @Test("store: a change re-encodes only its job, in place; other jobs and top-level keys stay byte-identical")
  func storeMerge() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let store = ReviewStore(stateDir: root.paths.stateDir)
    let other: JSONValue = ["id": "b", "status": "from_the_future", "repo": "x/y", "number": 2, "weird": ["keep": true]]
    let target: JSONValue = [
      "repo": "x/y", "number": 1, "requester": "u", "channel": "c", "threadTs": "t", "id": "a", "createdAt": 1, "status": "queued", "attempts": 0,
      "newField": "kept",
    ]
    try store.store.write(["version": 3, "jobs": [target, other]])
    #expect(store.nextQueued()?.id == "a")
    try store.update("a") {
      $0.status = .running
      $0.startedAt = 5
    }
    let v = store.store.read()
    #expect(v["version"] == 3)
    let jobs = try #require(v["jobs"]?.arrayValue)
    #expect(jobs[1] == other, "an undecodable status is never rewritten by another job's change")
    #expect(jobs[0].objectValue?.keys == ["repo", "number", "requester", "channel", "threadTs", "id", "createdAt", "status", "attempts", "newField", "startedAt"])
    #expect(jobs[0]["status"] == "running" && jobs[0]["newField"] == "kept")
    #expect(store.nextQueued() == nil, "an unknown status never reads as queued to the worker")
    #expect(try store.update("missing") { $0.status = .failed } == nil)
  }

  @Test("cleanupStaleReviews: known job dirs go, unknown ones stay; review/ branches in the clones are deleted")
  func staleCleanup() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let env = root.env(["GIT_CONFIG_NOSYSTEM": "1", "HOME": root.base])
    let ctx = ReviewContext(paths: root.paths, env: env, persona: PersonaContext(cfg: try root.config(), env: env), guardBinary: "/x/slackme-guard", home: root.base)
    let store = ctx.store
    try store.store.write(["jobs": [["id": "known1", "repo": "o/r", "number": 1, "status": "failed"]]])
    let jobs = JSPath.join(root.paths.reviewDir, "jobs")
    try FS.mkdirp(JSPath.join(jobs, "known1", "in"))
    try FS.mkdirp(JSPath.join(jobs, "dry-other"))
    let clone = root.paths.reviewClone(repo: "o/r")
    let git = try #require(ProcessRunner.resolveExecutable("git", path: "/usr/bin:/bin"))
    let sh = """
      set -e; mkdir -p "\(clone)"; cd "\(clone)"; "\(git)" init -q -b main .
      GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@example.com GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=a@example.com "\(git)" commit -q --allow-empty -m x
      "\(git)" branch review/pr-1-known1; "\(git)" branch review/pr-2-old; "\(git)" branch keep
      """
    let r = try await ProcessRunner.run(ProcessSpec("/bin/sh", ["-c", sh], environment: env.vars))
    #expect(r.exitCode == 0, "\(r.stderrText)")
    try await ReviewRunner(ctx: ctx, engine: nil, github: GitHubPoster(ctx: ctx)).cleanupStaleReviews()
    #expect(!FS.exists(JSPath.join(jobs, "known1")))
    #expect(FS.exists(JSPath.join(jobs, "dry-other")))
    let branches = try await ProcessRunner.run(ProcessSpec(git, ["-C", clone, "branch", "--format=%(refname:short)"], environment: env.vars)).stdoutText
    #expect(jsSplit(jsTrim(branches), "\n").sorted() == ["keep", "main"])
  }

  @Test("publisherFailure reads only the fixture HOME's transcript of that session")
  func publisherFailure() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let home = JSPath.join(root.base, "home")
    let env = root.env()
    let ctx = ReviewContext(paths: root.paths, env: env, persona: PersonaContext(cfg: try root.config(), env: env), guardBinary: "/x/slackme-guard", home: home)
    let p = SitePublisher(ctx: ctx, pages: nil, text: nil)
    let dir = JSPath.join(home, ".claude", "projects", JSRegex("[^A-Za-z0-9]", "g").replace(p.siteDir, with: "-"))
    try FS.mkdirp(dir)
    #expect(p.publisherFailure("0123abcd") == "게시 결과를 받지 못함")
    try FS.writeFile(JSPath.join(dir, "0123abcd-x.jsonl"), #"{"tool":"publish_files has been denied","input":"{\"read\":\"public\"}"}"#)
    #expect(p.publisherFailure("0123abcd") == "공개(public) 페이지는 사람 확인 없이는 바뀌지 않아요 — Share 범위를 조직으로 바꿔 주세요")
    try FS.writeFile(JSPath.join(dir, "0123abcd-x.jsonl"), #"{"tool":"get_artifact has been denied"}"#)
    #expect(p.publisherFailure("0123abcd") == "게시 권한이 거절됨")
    #expect(p.publisherFailure("ffffffff") == "게시 결과를 받지 못함")
  }

  @Test("shareable link only after a successful publish to a page others can open")
  func shareableLink() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let env = root.env()
    var cfg = try root.config()
    cfg.review.site = .init(slug: "s", url: "https://claude.ai/artifact/SITE")
    let ctx = ReviewContext(paths: root.paths, env: env, persona: PersonaContext(cfg: cfg, env: env), guardBinary: "/x/slackme-guard", home: root.base)
    let p = SitePublisher(ctx: ctx, pages: nil, text: nil)
    #expect(p.shareableLink(cfg, repo: "example-org/Example_Repo", number: 7) == nil, "no state yet")
    for (state, link) in [
      (#"{"ok":true,"read":"org","at":1}"#, true), (#"{"ok":true,"read":"owner","at":1}"#, false), (#"{"ok":false,"read":"org","at":1}"#, false),
      (#"{"ok":true,"at":1}"#, false), ("not json", false),
    ] {
      try FS.writeFile(p.stateFile, state)
      #expect((p.shareableLink(cfg, repo: "example-org/Example_Repo", number: 7) != nil) == link, "\(state)")
    }
    #expect(p.shareableLink(cfg, repo: "example-org/Example_Repo", number: 7) == nil)
    try FS.writeFile(p.stateFile, #"{"ok":true,"read":"users","at":1}"#)
    #expect(p.shareableLink(cfg, repo: "example-org/Example_Repo", number: 7) == "https://claude.ai/artifact/SITE#example-repo-7")
  }

  @Test("knowledge/reviews.md is written from the store, and never with a suspicious string in it")
  func knowledgeWrite() throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let env = root.env(["PRIVATE_TERMS": "zzfakesidezz"])
    let ctx = ReviewContext(paths: root.paths, env: env, persona: PersonaContext(cfg: try root.config(), env: env), guardBinary: "/x/slackme-guard", home: root.base)
    var job = ReviewJob(id: "a", repo: "example-org/example-repo", number: 7, requester: "u", channel: "c", threadTs: "t", createdAt: 0, status: .posted, result: fakeResult(1))
    try ctx.store.mutate { $0.append(job.json) }
    ReviewKnowledge.write(ctx)
    let file = ReviewKnowledge.file(root.paths)
    #expect(try FS.readText(file).contains("## example-repo#7 — t"))
    FS.rm(file)
    job.id = "b"
    job.result?.findings[0].titleKo = "zzfakesidezz 지적"
    job.result?.reviewedAt += 1  // another reviewed commit (the same headSha:reviewedAt is listed once)
    try ctx.store.mutate { $0.append(job.json) }
    ReviewKnowledge.write(ctx)
    #expect(!FS.exists(file))
  }

  @Test("the review's children are its own (killChildren never reaches the pack host)")
  func ownRegistry() throws {
    let h = try Harness()
    #expect(h.ctx.children !== ChildRegistry.shared)
    #expect(h.ctx.children.alive.isEmpty)
  }

  @Test("without A's engine a review fails at once: no gh, no git, no clone")
  func notWired() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let stubs = try StubCLI()
    defer { stubs.remove() }
    try stubs.install("gh")
    try stubs.install("git")
    let env = root.env(["PATH": stubs.path()])
    let ctx = ReviewContext(paths: root.paths, env: env, persona: PersonaContext(cfg: try root.config(), env: env), guardBinary: "/x/slackme-guard", home: root.base)
    let job = ReviewJob(id: "j1", repo: "example-org/example-repo", number: 7, requester: "u", channel: "c", threadTs: "t", createdAt: 0, status: .running)
    await #expect(throws: (any Error).self) { try await ReviewRunner(ctx: ctx, engine: nil, github: GitHubPoster(ctx: ctx)).run(job, cfg: try root.config()) }
    #expect(stubs.calls("gh").isEmpty && stubs.calls("git").isEmpty)
    #expect(!FS.exists(root.paths.reviewDir))
  }

  @Test("the CLI names slackme-guard by an absolute path, even when started by a relative one")
  func absoluteGuard() {
    #expect(JSPath.isAbsolute(ReviewCLI.currentExecutable))
  }

  @Test("stage requests: models, timeouts, cwd per stage, one review-bash guard on stage B, none on A and C, no schema on A (A's)")
  func stageRequests() throws {
    let h = try Harness()
    var cfg = h.cfg
    cfg.review.timeoutMin = 7
    let job = ReviewJob(id: "j1", repo: "example-org/example-repo", number: 7, requester: "u", channel: "c", threadTs: "t", createdAt: 0, status: .running)
    let d = ReviewRunner.dirs(h.ctx.paths, job: job)
    #expect(d.branch == "review/pr-7-j1" && d.clone == h.ctx.paths.reviewClone(repo: "example-org/example-repo"))
    let a = ReviewRunner.adversarialRequest(cfg, d)
    #expect(a.stage == .adversarial && a.cwd == d.inDir && a.jobDir == d.root && a.timeout == .seconds(420) && a.model == cfg.review.agyModel)
    #expect(a.extraDirs.isEmpty && a.hooks.isEmpty)
    #expect(a.schema == nil, "AGY_SCHEMA is A's (agyArgs)")
    cfg.review.agyFullCheckout = true
    #expect(ReviewRunner.adversarialRequest(cfg, d).extraDirs == [d.wt])
    let b = ReviewRunner.codeReviewRequest(cfg, d, ctx: h.ctx)
    #expect(b.prompt == "/code-review high review/pr-7-j1" && b.cwd == d.wt && b.model == cfg.review.claudeModel && b.timeout == .seconds(420))
    #expect(b.hooks == [HookCommand.guardHook(.reviewBash, matcher: "Bash", binary: h.ctx.guardBinary, dataRoot: h.ctx.paths.dataRoot)])
    let c = ReviewRunner.verifyRequest(cfg, d, prompt: "p", system: "s")
    #expect(c.stage == .verify && c.cwd == d.root && c.hooks.isEmpty && c.system == "s" && c.prompt == "p")
    #expect(try h.ctx.verifySystem().contains("You are Alex's final reviewer"))
  }

  @Test("review-dry --saved prints the write-ups without any model; usage and unwired renderer say so")
  func cli() async throws {
    let root = try TempDataRoot()
    defer { root.remove() }
    let env = root.env()
    let c = CommandContext(paths: root.paths, env: env, args: ["example-org/example-repo", "7", "--saved"])
    try FS.writeFile(root.paths.state("review-dry-example-org__example-repo-7.json"), JSONWriter.stringify(fakeResult(2).json, indent: 2))
    let lines = OSAllocatedUnfairLock(initialState: [String]())
    let code = await ReviewCLI.reviewDry(c, parts: ReviewCommandParts(), executable: "/x/slackme-bot", out: { s in lines.withLock { $0.append(s) } }, err: { _ in })
    #expect(code == 0)
    let text = lines.withLock { $0 }.joined(separator: "\n")
    #expect(text.contains("=== doc section ===\n## example-repo #7 · t") && text.contains("=== github plan ===") && text.contains("=== slack ===\n#7 봤는데 실질적인 이슈 2개 있어요"))
    let errs = OSAllocatedUnfairLock(initialState: [String]())
    #expect(await ReviewCLI.reviewDry(CommandContext(paths: root.paths, env: env, args: ["x"]), parts: ReviewCommandParts(), out: { _ in }, err: { s in errs.withLock { $0.append(s) } }) == 1)
    #expect(errs.withLock { $0 }.first?.hasPrefix("사용법: review-dry") == true)
    #expect(await ReviewCLI.siteBuild(CommandContext(paths: root.paths, env: env, args: []), parts: ReviewCommandParts(), out: { _ in }, err: { _ in }) == 2)
    let pages = FakeReviewPages(html: "<html>x</html>")
    let built = OSAllocatedUnfairLock(initialState: [String]())
    #expect(await ReviewCLI.siteBuild(CommandContext(paths: root.paths, env: env, args: []), parts: ReviewCommandParts(pages: pages), out: { s in built.withLock { $0.append(s) } }, err: { _ in }) == 0)
    #expect(built.withLock { $0 }.first?.hasPrefix("리뷰 0건 → ") == true)
  }
}
