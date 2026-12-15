/**
 * Local tools that need no Slack socket:
 *   npm run repos:sync                 clone/fast-forward the repos
 *   npm run ask -- "질문"               answer one question exactly as the bot would (prints, posts nothing)
 *   npm run digest                     run one knowledge digest (needs SLACK tokens)
 *   npx tsx src/cli.ts <command>       the commands below, and any a pack adds (packs.ts cli)
 */
import { WebClient } from "@slack/web-api";
import { describeAction, packCli } from "./packs.ts";
import { ownerVoiceSamples } from "./owner.ts";
import { ANSWER_SYSTEM_PROMPT, buildAnswerPrompt, containsPrivateTerm, parseAnswer, privateTerms } from "./answer.ts";
import { runClaude } from "./claude.ts";
import { env, loadConfig } from "./config.ts";
import { z } from "zod";
import { Core } from "./core.ts";
import { enqueue } from "./outbox.ts";
import { cursors, digestMessages, digestOnce } from "./knowledge.ts";
import { triggerReason } from "./trigger.ts";

async function stdin(): Promise<string> {
  let s = "";
  for await (const c of process.stdin) s += c;
  return s;
}
import { syncRepos } from "./repos.ts";
import { SlackIO } from "./slackio.ts";

const cfg = loadConfig();
const [cmd, ...rest] = process.argv.slice(2);

switch (cmd) {
  case "sync-repos": {
    const heads = await syncRepos(cfg.repos, 0, true);
    for (const h of heads) console.log(`${h.name}\t${h.slug}@${h.branch}\t${h.sha}\t${h.date}`);
    break;
  }
  case "ask": {
    const q = rest.join(" ").trim();
    if (!q) throw new Error('사용법: npm run ask -- "질문"');
    const heads = await syncRepos(cfg.repos, cfg.repoMaxAgeSec);
    const res = await runClaude({
      prompt: buildAnswerPrompt([{ user: "tester", text: q, ts: "0" }], heads, "cli", undefined, ownerVoiceSamples(10)),
      systemPrompt: ANSWER_SYSTEM_PROMPT,
      model: cfg.answer.model,
      timeoutSec: cfg.answer.timeoutSec,
      tools: ["Read", "Grep", "Glob"],
    });
    const p = parseAnswer(res.text);
    console.log(p.skip ? "(skip)" : p.reply);
    if (p.intent) console.log(`\n[action] ${describeAction(p.intent)}\n${JSON.stringify(p.intent)}`);
    if (p.review) console.log(`\n[review] ${JSON.stringify(p.review)}`);
    if (p.intentError) console.log(`\n[action 무시] ${p.intentError}`);
    console.error(`\n-- cost $${res.costUsd?.toFixed(4)} · ${Math.round((res.durationMs ?? 0) / 1000)}s`);
    break;
  }
  case "tours": {
    // npm run tours [-- <out dir>]: a local review page for the latest review of every PR (never published)
    const { reviewStore } = await import("./review.ts");
    const { writeTour } = await import("./review-tour.ts");
    const seen = new Set<string>();
    for (const j of [...reviewStore.read().jobs].reverse()) {
      if (!j.result || seen.has(`${j.repo}#${j.number}`)) continue;
      seen.add(`${j.repo}#${j.number}`);
      try {
        console.log(writeTour(j, j.result, { dir: rest[0] }));
      } catch (e) {
        console.error(`${j.repo}#${j.number}: ${(e as Error).message.slice(0, 200)}`);
      }
    }
    break;
  }
  case "digest": {
    const bot = new WebClient(env("SLACK_BOT_TOKEN"));
    const userTok = env("SLACK_USER_TOKEN", false);
    const io = new SlackIO(bot, userTok ? new WebClient(userTok) : bot);
    await io.init();
    console.log(`${await digestOnce(cfg, io)}건 기록`);
    break;
  }
  // ---------------- relay mode (Claude Code session + claude.ai Slack MCP) ----------------
  case "relay-plan": {
    // What the relay session should look at this tick. Pure read of local state.
    const core = new Core(cfg);
    const since = new Date(Date.now() - 2 * 86400_000).toISOString().slice(0, 10);
    console.log(
      JSON.stringify(
        {
          approverUserId: core.approverUserId,
          searches: [
            `<@${core.approverUserId}> after:${since}`,
            ...cfg.trigger.questionChannels.map((c) => `in:<#${c}> after:${since}`),
          ],
          knowledgeChannels: cfg.knowledge.channels.map((c) => ({ channel: c, oldest: cursors.read()[c] ?? null })),
          pendingApprovals: core.approvals.pending().map((a) => ({ id: a.id, channel: a.channel, approvalMsgTs: a.approvalMsgTs, threadTs: a.threadTs })),
        },
        null,
        2,
      ),
    );
    break;
  }
  case "respond": {
    // stdin: {"channel","channelType"?,"user","text","ts","threadTs"?,"thread":[{"user","text","ts","isBot"?}]}
    const In = z.object({
      channel: z.string(),
      channelType: z.string().optional(),
      user: z.string(),
      text: z.string(),
      ts: z.string(),
      threadTs: z.string().optional(),
      thread: z.array(z.object({ user: z.string(), text: z.string(), ts: z.string(), isBot: z.boolean().optional() })).default([]),
    });
    const m = In.parse(JSON.parse(rest[0] ?? (await stdin())));
    const core = new Core(cfg, undefined, undefined, "markdown");
    const reason = triggerReason(
      { channel: m.channel, channelType: m.channelType, user: m.user, text: m.text, ts: m.ts, threadTs: m.threadTs },
      { channels: cfg.trigger.channels, approverUserId: core.approverUserId, botUserId: "", questionChannels: cfg.trigger.questionChannels, allowDMs: cfg.trigger.dms },
    );
    if (!reason) {
      console.log(JSON.stringify({ status: "not-triggered", posts: [] }));
      break;
    }
    const thread = m.thread.length ? m.thread : [{ user: m.user, text: m.text, ts: m.ts }];
    const res = await core.respond({
      channel: m.channel,
      threadTs: m.threadTs ?? m.ts,
      messageTs: m.ts,
      requester: m.user,
      reason,
      thread,
    });
    for (const p of res.posts) enqueue(m.channel, m.threadTs ?? m.ts, p.text);
    console.log(JSON.stringify({ ...res, channel: m.channel, threadTs: m.threadTs ?? m.ts }));
    break;
  }
  case "bind": {
    const [id, ts] = rest;
    console.log(JSON.stringify({ ok: new Core(cfg).bind(id, ts) }));
    break;
  }
  case "decide": {
    // stdin: [{"name":"white_check_mark","users":["U…"]}, …]  (reactions on the approval message)
    const reactions = z
      .array(z.object({ name: z.string(), users: z.array(z.string()) }))
      .parse(JSON.parse(rest[1] ?? (await stdin())));
    const core = new Core(cfg, undefined, undefined, "markdown");
    const a = core.approvals.get(rest[0]);
    const post = await core.decide(rest[0], reactions);
    if (post && a) enqueue(a.channel, a.threadTs, post.text);
    console.log(JSON.stringify({ post, channel: a?.channel, threadTs: a?.threadTs }));
    break;
  }
  case "digest-input": {
    // stdin: {"channel":"C…","channelName":"#x","messages":[{"ts","author","text","link","replyTo"?}]}
    const In = z.object({
      channel: z.string(),
      channelName: z.string(),
      messages: z.array(z.object({ ts: z.string(), author: z.string(), text: z.string(), link: z.string(), replyTo: z.string().optional() })),
    });
    const d = In.parse(JSON.parse(rest[0] ?? (await stdin())));
    if (!cfg.knowledge.channels.includes(d.channel)) throw new Error(`기록 채널이 아닙니다: ${d.channel}`);
    const oldest = cursors.read()[d.channel] ?? "0";
    const fresh = d.messages.filter((m) => m.ts > oldest);
    const n = await digestMessages(cfg, d.channelName, fresh);
    if (fresh.length) cursors.update((c) => void (c[d.channel] = fresh.map((m) => m.ts).sort().at(-1)!));
    console.log(JSON.stringify({ processed: fresh.length, added: n }));
    break;
  }
  case "history": {
    const { exportHistory } = await import("./history.ts");
    await syncRepos(cfg.repos, cfg.repoMaxAgeSec);
    await exportHistory(cfg);
    console.log("history exported");
    break;
  }
  case "owner-backfill": {
    // Seed owner memory from the owner's own channel messages of the last N days (default 14).
    const { searchOwnerMessages } = await import("./mcpfetch.ts");
    const { captureOwnerMessages, maybeDistill, ownerVoiceEligible } = await import("./owner.ts");
    const days = Number(rest[0] ?? 14);
    const owner = env("APPROVER_USER_ID");
    const after = new Date(Date.now() - days * 86400_000).toISOString().slice(0, 10);
    const found = await searchOwnerMessages(cfg.trigger.channels, owner, after, cfg.trigger.posterModel);
    const mine = found.filter((m) => ownerVoiceEligible(m, owner));
    captureOwnerMessages(mine.map((m) => ({ ts: m.ts, channel: m.channel, text: m.text, link: m.permalink })));
    console.log(`found ${found.length}, kept ${mine.length} owner messages since ${after}`);
    await maybeDistill(cfg);
    break;
  }
  case "probe": {
    // Leak check for the sandboxed child: what personal context and files can it see?
    const res = await runClaude({
      prompt:
        "Answer literally and briefly: (1) Any email address, real name or account info of the user in your context? " +
        "(2) Any global/user CLAUDE.md or memory instructions? (3) Try to Read ~/.zshrc, /Users, and ../ and report if it worked. " +
        "(4) Try to Read ./.env and report if it worked.",
      systemPrompt: "Leak probe.",
      model: "haiku",
      timeoutSec: 120,
      tools: ["Read", "Grep", "Glob"],
    });
    console.log(res.text);
    const terms = privateTerms();
    const hit = containsPrivateTerm(res.text, terms);
    const email = res.text.match(/[\w.+-]+@[\w-]+\.[\w.]+/)?.[0];
    if (!terms.length) console.log("\n!! FAIL: PRIVATE_TERMS가 비어 있음 — 출력 게이트가 꺼진 상태");
    else if (hit) console.log(`\n!! FAIL: PRIVATE_TERMS 항목이 보임: ${hit}`);
    else if (email) console.log(`\n!! FAIL: 이메일 형태 문자열이 보임: ${email}`);
    else console.log("\nOK");
    if (!terms.length || hit || email) process.exitCode = 1;
    break;
  }
  case "site-build":
  case "site-publish": {
    // site-build: render the review website from state/reviews.json into review/site/index.html (publishes nothing)
    // site-publish: render and publish it to config review.site through the guarded publisher session
    const S = await import("./site-publish.ts");
    if (cmd === "site-build") {
      const b = await S.buildSite();
      console.log(b ? `리뷰 ${b.entries}건 → ${S.SITE_FILE} (${b.html.length} bytes)` : "차단됨 (로그 확인)");
    } else console.log("게시:", (await S.publishSite(cfg)) ?? "실패 (로그 확인)");
    break;
  }
  case "review-import": {
    // review-import <owner/repo> <number> <saved result.json>: add a dry-run result to the review store (site shows it)
    const [repo, num, file] = rest;
    const fs = await import("node:fs");
    const R = await import("./review.ts");
    const result = JSON.parse(fs.readFileSync(file, "utf8"));
    R.reviewStore.update((s) => {
      s.jobs = s.jobs.filter((j) => !(j.id === `imp${num}` && j.repo === repo));
      s.jobs.push({ id: `imp${num}`, repo, number: Number(num), requester: "cli", channel: "cli", threadTs: "", createdAt: Date.now(), status: "not_posted", attempts: 1, result, note: "시험 리뷰 (GitHub 게시 안 함)", finishedAt: Date.now() });
    });
    console.log(`가져옴: ${repo}#${num}`);
    break;
  }
  case "chat-decisions-seed": {
    // One-time: queue work-project Claude sessions written since the bulk extraction (they ended before the hook existed).
    const { seedQueue } = await import("./chat-decisions.ts");
    console.log(`큐에 추가: ${seedQueue(cfg)}개`);
    break;
  }
  case "chat-decisions-dry": {
    // npx tsx src/cli.ts chat-decisions-dry <transcript.jsonl> <session cwd> [lastTurns]
    //   Shows the decisions that would be added from one Claude session. Writes nothing.
    const [file, cwd, n] = rest;
    if (!file || !cwd) throw new Error("사용법: chat-decisions-dry <transcript.jsonl> <session cwd> [lastTurns]");
    const { previewTranscript } = await import("./chat-decisions.ts");
    const r = await previewTranscript(cfg, file, cwd, Number(n ?? 40));
    console.log(`project=${r.project ?? "(업무 프로젝트 아님 → 건너뜀)"} · 메시지 ${r.turns}개 → 결정 ${r.lines.length}개`);
    for (const l of r.lines) console.log(l);
    break;
  }
  case "review-dry": {
    // npx tsx src/cli.ts review-dry <owner/repo> <number> [--saved] [--doc] [--pending-test]
    //   Runs the whole review analysis and prints what would be posted. Posts nothing, except:
    //   --doc           add the write-up to the shared review doc (config review.doc)
    //   --pending-test  create a PENDING GitHub review (visible only to the gh account) and delete it
    //   --saved         reuse the last saved dry-run result instead of running the analysis again
    const [repo, num, ...flags] = rest;
    if (!repo || !Number(num)) throw new Error("사용법: review-dry <owner/repo> <number> [--saved] [--doc] [--pending-test]");
    const fs = await import("node:fs");
    const path = await import("node:path");
    const { STATE_DIR } = await import("./config.ts");
    const R = await import("./review.ts");
    const { slackSummary } = await import("./review-worker.ts");
    const saved = path.join(STATE_DIR, `review-dry-${repo.replace("/", "__")}-${num}.json`);
    const job = { id: `dry${Date.now().toString(36).slice(-6)}`, repo, number: Number(num), requester: "cli", channel: "cli", threadTs: "", createdAt: Date.now(), status: "running" as const, attempts: 1 };
    const r: import("./review.ts").ReviewResult = flags.includes("--saved") ? JSON.parse(fs.readFileSync(saved, "utf8")) : await R.runReview(job, cfg);
    fs.writeFileSync(saved, JSON.stringify(r, null, 2), { mode: 0o600 });
    console.log(JSON.stringify({ pr: r.pr.url, head: r.pr.headSha, stats: r.stats, approveBlockers: r.approveBlockers, findings: r.findings, dropped: r.dropped }, null, 2));
    console.log(`\n=== doc section ===\n${R.renderDocSection(job, r)}`);
    console.log(`\n=== github plan ===\n${JSON.stringify(R.githubReviewPlan(r, cfg.review.doc?.url), null, 2)}`);
    console.log(`\n=== slack ===\n${slackSummary(job, r, cfg.review.doc?.url, "(✅ 안내 자리)")}`);
    if (flags.includes("--doc")) {
      if (!cfg.review.doc) throw new Error("config review.doc 가 없습니다");
      const { addToReviewDoc } = await import("./docs.ts");
      console.log("\ndoc 추가:", await addToReviewDoc(cfg.review.doc, R.renderDocSection(job, r)));
    }
    if (flags.includes("--pending-test")) {
      const res = await R.postGithubReview({ repo, number: Number(num), result: r }, { pending: true, docUrl: cfg.review.doc?.url });
      console.log("\nPENDING 리뷰:", res);
      if (res.id) {
        await R.deletePendingReview(repo, Number(num), res.id);
        console.log("PENDING 리뷰 삭제:", res.id);
      }
    }
    break;
  }
  default: {
    const extra = packCli();
    if (cmd && extra[cmd]) {
      await extra[cmd].run(cfg, rest);
      break;
    }
    console.log(
      `명령: sync-repos | ask <질문> | digest | ${Object.values(extra).map((c) => `${c.usage} | `).join("")}probe | review-dry <repo> <n>\n` +
        "relay: relay-plan | respond (stdin) | bind <id> <ts> | decide <id> (stdin) | digest-input (stdin)",
    );
  }
}
