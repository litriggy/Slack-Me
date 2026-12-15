import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import dotenv from "dotenv";
import { z } from "zod";

/** The code: src/, scripts/, node_modules/, vendor/, templates/. Read-only inside the shared app (a signed bundle). */
export const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
/**
 * This install's data: config/, .env, workspace/, state/, review/, profile/, .claude-home/. The app sets
 * SLACKME_DATA_ROOT for an install whose data lives elsewhere, e.g. ~/Library/Application Support/SlackMe; unset —
 * an install run straight from its checkout — it is the checkout itself.
 */
export const DATA_ROOT = process.env.SLACKME_DATA_ROOT ? path.resolve(process.env.SLACKME_DATA_ROOT) : ROOT;
// Children (hooks, workers) run elsewhere: give them the absolute path, never a relative one.
if (process.env.SLACKME_DATA_ROOT) process.env.SLACKME_DATA_ROOT = DATA_ROOT;
/**
 * The ONLY directory the answering model runs in: repos/, knowledge/, AGENTS.md. No secrets live here.
 * It sits under the real home tree on purpose: Claude Code's CLAUDE.md auto-discovery walks UP the
 * real filesystem ancestry of cwd (an overridden $HOME doesn't stop it), so the owner's global
 * ~/.claude/CLAUDE.md is picked up as working-style context.
 * Moving WORKSPACE outside /Users/<owner> (e.g. /Users/Shared/...) is how to turn that off again.
 */
export const WORKSPACE = path.join(DATA_ROOT, "workspace");
export const REPOS_DIR = path.join(WORKSPACE, "repos");
export const KNOWLEDGE_DIR = path.join(WORKSPACE, "knowledge");
/** Overridable for tests only (so they never touch the live bot's state). */
export const STATE_DIR = process.env.SLACKME_TEST_STATE_DIR || path.join(DATA_ROOT, "state");
/** config/slackme.json; an install set up before the rename keeps its config/ambient-cs.json. */
export const CONFIG_NAMES = ["slackme.json", "ambient-cs.json"] as const;
export const CONFIG_FILE =
  CONFIG_NAMES.map((n) => path.join(DATA_ROOT, "config", n)).find((f) => fs.existsSync(f)) ?? path.join(DATA_ROOT, "config", CONFIG_NAMES[0]);
/** Empty HOME for sandboxed `claude` runs (see claude.ts). */
export const SANDBOX_HOME = path.join(DATA_ROOT, ".claude-home");
/** PR review work area: jobs/, repos/ (bare clones + worktrees), site/. */
export const REVIEW_DIR = path.join(DATA_ROOT, "review");
export const PROFILE_DIR = path.join(DATA_ROOT, "profile");

dotenv.config({ path: path.join(DATA_ROOT, ".env"), quiet: true });

const RepoSchema = z.object({
  name: z.string().regex(/^[A-Za-z0-9._-]+$/),
  slug: z.string().regex(/^[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+$/),
  branch: z.string().default("main"),
});

/** Top level kept loose: blocks a pack owns (packs.ts) stay in the parsed config as they are, for the pack to read. */
const ConfigSchema = z.looseObject({
  /**
   * Who the bot speaks as. The owner's install sets these in its config; a shared install gets them from the app's
   * setup screen. Empty name → APPROVER_NAME from .env, else "the owner".
   */
  principal: z
    .object({
      name: z.string().default(""),
      /** e.g. "a backend engineer on the payments team" (persona line). */
      role: z.string().default(""),
      /** Shorter form for the memory distiller, e.g. "a backend engineer". */
      roleShort: z.string().default(""),
      pronoun: z.enum(["he", "she", "they"]).default("they"),
      /** The principal's own decision patterns, given to the answering model word for word. */
      patterns: z.array(z.string()).default([]),
    })
    .prefault({}),
  /** https://<workspace>.slack.com — the app's "open in Slack" links. */
  slack: z.object({ workspaceUrl: z.string().default("") }).prefault({}),
  /** The Slack-notification watcher (needs Full Disk Access). Off: the bot just polls. */
  watcher: z.object({ enabled: z.boolean().default(true) }).prefault({}),
  persona: z
    .object({
      /** Learn the principal's tone and current positions from their own channel messages. */
      learnVoice: z.boolean().default(true),
    })
    .prefault({}),
  /** The scope gate's fixed replies (scope.ts). Empty: a pack's wording, else the generic sentence. */
  scope: z
    .object({
      /** Posted when a question is about a person or a private project (and quoted in the answer prompt). */
      refusal: z.string().default(""),
      /** Posted when a direct question is not about work. */
      offTopicRefusal: z.string().default(""),
    })
    .prefault({}),
  repos: z.array(RepoSchema).default([]),
  repoMaxAgeSec: z.number().int().positive().default(300),
  repoRefreshIntervalSec: z.number().int().positive().default(900),
  answer: z.object({
    /** Deep questions (the router decides): reasoning over code/design. */
    model: z.string().default("sonnet"),
    deepEffort: z.enum(["low", "medium", "high", "xhigh", "max"]).default("high"),
    /** Quick questions: lookups, statuses, hand-offs. */
    quickModel: z.string().default("sonnet"),
    quickEffort: z.enum(["low", "medium", "high", "xhigh", "max"]).default("medium"),
    /** Router + "on it" acknowledgement. */
    routerModel: z.string().default("haiku"),
    timeoutSec: z.number().int().positive().default(300),
    maxConcurrent: z.number().int().min(1).default(2),
    threadMessages: z.number().int().min(1).default(30),
  }).prefault({}),
  trigger: z.object({
    /** Hard allowlist: events from any other channel are dropped before anything else runs. Empty: DMs only (if on). */
    channels: z.array(z.string().regex(/^[CG][A-Z0-9]+$/)).default([]),
    questionChannels: z.array(z.string()).default([]),
    /** Also answer 1:1 DMs sent to the approver (group DMs never). Off-topic DMs are skipped silently. */
    dms: z.boolean().default(false),
    poster: z.enum(["mcp", "bot"]).default("mcp"),
    posterModel: z.string().default("haiku"),
    /** live: post. shadow: write the answer to the log only (a shared install starts here). POST_MODE in .env wins. */
    postMode: z.enum(["live", "shadow"]).default("live"),
    /**
     * Start every post with the old 🤖 marker. Every SlackMe install ignores marked posts, so bots of different
     * people in one channel never answer each other. Off: posts are unmarked and recognised through posted.ts.
     */
    markPosts: z.boolean().default(false),
    /** Passive triggers (question channels, thread follow-ups): at most this many answers per thread per 24 h. 0 = no cap. */
    maxRepliesPerThread: z.number().int().min(0).default(0),
  }).prefault({}),
  poll: z
    .object({
      daySec: z.number().int().min(60).default(180),
      nightSec: z.number().int().min(60).default(900),
      /** Daytime idle backoff ceiling. Own messages make no notification, so this bounds their latency. */
      dayMaxSec: z.number().int().min(60).default(300),
      dayStartHour: z.number().int().min(0).max(23).default(8),
      dayEndHour: z.number().int().min(1).max(24).default(23),
    })
    .optional(),
  knowledge: z.object({
    channels: z.array(z.string()).default([]),
    intervalSec: z.number().int().positive().default(1800),
    model: z.string().default("sonnet"),
    maxDecisionsKb: z.number().int().positive().default(48),
    /** Commit authors whose messages count as team decisions (e.g. to leave out an upstream project's commits). */
    teamAuthors: z.array(z.string()).optional(),
    /** Owner's Claude memory dirs; `project` notes are copied to knowledge/owner-notes. */
    ownerNotesDirs: z.array(z.string()).optional(),
    /** The owner's own profile files (style, decisions, preferences) → knowledge/owner-profile/. */
    ownerProfileFiles: z.array(z.string()).optional(),
    /**
     * Decisions from the owner's new Claude Code sessions (queued by a global SessionEnd/PreCompact hook) →
     * knowledge/owner-chat-decisions.md. Only sessions whose cwd is inside one of `projects` are read.
     */
    chatDecisions: z
      .object({
        projects: z.array(z.string()).default([]),
        intervalMin: z.number().int().positive().default(30),
        model: z.string().default("sonnet"),
      })
      .optional(),
  }).prefault({}),
  /** Pull-request review on request (src/review.ts). */
  review: z
    .object({
      enabled: z.boolean().default(true),
      /** Repos the bot may review: "owner/name" or "owner/*". Anything else is refused in code. */
      repos: z.array(z.string()).default([]),
      agyBin: z.string().default("agy"),
      agyModel: z.string().default("gemini-4-neon-xhigh"),
      /** false: Gemini gets pr.json + the diff only. true: also the PR-head checkout. */
      agyFullCheckout: z.boolean().default(false),
      claudeModel: z.string().default("opus"),
      codeReviewLevel: z.enum(["low", "medium", "high", "xhigh"]).default("high"),
      /** Per stage. */
      timeoutMin: z.number().int().positive().default(25),
      /** Diff size the models get; bigger diffs are cut and can never be approved. */
      maxDiffKb: z.number().int().positive().default(400),
      /**
       * false (default): every GitHub review waits for the owner's ✅ on the Slack summary — he reads a draft
       * before anything is posted in his name. true: the owner's OWN requests post right away.
       */
      ownerAutoPost: z.boolean().default(false),
      /**
       * true: a clean review that passes every approval condition is approved on GitHub right away, for any
       * requester. Reviews with issues (line comments) still wait for the owner's ✅.
       */
      autoApprove: z.boolean().default(false),
      approvalTtlHours: z.number().positive().default(24),
      maxQueue: z.number().int().positive().default(5),
      /** Review runs per PR per 24h (all requesters, reruns included). */
      maxRunsPerPrPerDay: z.number().int().positive().default(8),
      /** Legacy: the shared Claude Docs page write-ups were added to, used only when `site` is not set. */
      doc: z.object({ id: z.string(), bodyId: z.string(), anchorId: z.string().optional(), url: z.string() }).optional(),
      /** The shared review website (artifact), republished after each review; the owner shares it once. */
      site: z.object({ slug: z.string(), url: z.string() }).optional(),
    })
    .prefault({}),
});

export type Config = z.infer<typeof ConfigSchema>;
export type RepoSpec = z.infer<typeof RepoSchema>;

/** Checks packs add for the config blocks they own (packs.ts); each throws on a bad block. */
export const configChecks: ((cfg: Config) => void)[] = [];

export function loadConfig(file = CONFIG_FILE): Config {
  const cfg = ConfigSchema.parse(JSON.parse(fs.readFileSync(file, "utf8")));
  // Question and knowledge channels can never widen the allowlist.
  const allow = new Set(cfg.trigger.channels);
  cfg.trigger.questionChannels = cfg.trigger.questionChannels.filter((c) => allow.has(c));
  cfg.knowledge.channels = cfg.knowledge.channels.filter((c) => allow.has(c));
  for (const check of configChecks) check(cfg);
  return cfg;
}

/** live or shadow: POST_MODE in the environment (.env) wins over the config. */
export function postMode(cfg: Config): "live" | "shadow" {
  const env = process.env.POST_MODE?.trim();
  if (env === "shadow" || env === "live") return env;
  return cfg.trigger.postMode;
}

export function expandHome(p: string): string {
  return p.startsWith("~/") ? path.join(os.homedir(), p.slice(2)) : p;
}

export function env(name: string, required = true): string {
  const v = process.env[name]?.trim() ?? "";
  if (required && !v) throw new Error(`환경변수 ${name}이(가) 비어 있습니다 (.env 확인)`);
  return v;
}
