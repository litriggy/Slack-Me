// SlackMeReview (agent E): pull-request review on request.
//
//   ReviewGuard        review-guard.ts hunks, allowlist, diagram steps
//   ReviewAnalysis     review.ts extractJson, normalizePath, compactDeletions, finalize, githubReviewPlan
//   VerifierOutput     review.ts VerifierOut (the zod schema) + parseVerifierOutput
//   ReviewWriteups     review.ts renderDocSection, review-worker.ts slackSummary
//   ReviewKnowledge    review-knowledge.ts (knowledge/reviews.md, SEAMS L2)
//   ReviewStore        state/reviews.json
//   ReviewPipeline     review.ts enqueue, job dirs, stage prompts/requests (runs: A's ReviewEngine, L3), runReview
//   GitHubPoster       review.ts postGithubReview / deletePendingReview (gh, connector env)
//   DocsWriter         docs.ts (claude -p, the docs guard hook, DocsExpectation)
//   SitePublisher      site-publish.ts (claude --bg/stop/rm, the site guard hooks, SiteExpectation; pages: ReviewPages)
//   ReviewWorker       review-worker.ts: the @BotActor ReviewService
//
// Every symbol lives in a type, so nothing collides with another module's free functions.
import SlackMeKit
import SlackMeKnowledge
import SlackMeSlack

/// The module's namespace marker (wave 0).
public enum Review {}
