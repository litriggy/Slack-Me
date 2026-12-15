/**
 * Who the bot speaks as, for prompts and fixed texts. The config's `principal` names them (set in the config file or
 * from the app's setup screen). A missing name falls back to APPROVER_NAME, then "the owner".
 *
 * Templates use {{>slot}} overlays, {{#flag}}…{{/flag}} blocks and {{token}} placeholders, filled in that order:
 *   {{>slot}}                                                   a named passage: a pack's wording (packs.ts slots), else
 *                                                               the generic default below (SLOT_DEFAULTS)
 *   {{name}} {{NAME}} {{role}} {{roleShort}} {{nameRole}}       "Alex", "ALEX", the role line, "Alex (…)"
 *   {{roleDash}}                                                " — <role> —" or ","
 *   {{he}} {{him}} {{his}} {{himself}} {{He}} {{His}} {{HIS}}  pronoun forms for he / she / they
 *   {{hes}}                                                     "he's" / "she's" / "they're"
 *   {{s}}                                                       verb ending: "types" / "type" ("{{he}} type{{s}}")
 *   {{nameI}} {{nameDa}}                                        Korean particles: "Alex가" / "민준이", "Alex다" / "민준이다"
 *   {{patternsSentence}}                                        " His recurring patterns: a; b." or ""
 *   {{refusalPersonal}} {{refusalOffTopic}}                     the scope gate's fixed replies (config, pack, default)
 *   {{reviewLinks}} {{reviewRepo}} {{reviewScope}}              the review allowlist in words (config review.repos)
 *   {{#review}} {{#actions}} + every flag a pack adds           kept only when that feature is configured
 */
import { type Config, loadConfig } from "./config.ts";
import { packFlags, packSlots, packText } from "./packs.ts";

export type Principal = Config["principal"];
export type PersonaFlags = Record<string, boolean>;

const PRONOUNS = {
  he: { he: "he", him: "him", his: "his", himself: "himself", hes: "he's", s: "s" },
  she: { he: "she", him: "her", his: "her", himself: "herself", hes: "she's", s: "s" },
  they: { he: "they", him: "them", his: "their", himself: "themselves", hes: "they're", s: "" },
} as const;

const DEFAULT_PRINCIPAL: Principal = { name: "", role: "", roleShort: "", pronoun: "they", patterns: [] };

export const DEFAULT_REFUSAL_PERSONAL = "이 봇은 업무 질문에만 답합니다. 개인 정보나 개인 프로젝트에 관한 내용은 어떤 사유로도 답하지 않습니다.";
export const DEFAULT_REFUSAL_OFF_TOPIC = "이 봇은 업무 관련 질문에만 답합니다.";

/**
 * The generic wording of every {{>slot}}. A pack replaces any of them with its own (packs.ts); without one, these keep
 * the prompts about "the team's work" and nothing more specific.
 */
export const SLOT_DEFAULTS: Record<string, string> = {
  // answer persona (answer.ts)
  techWords: "PR, 머지, 승인, 배포, CI",
  doIt: "",
  systemDoes: "a PR review it queued, an approval request",
  docs: "design docs in the repos (docs/, ADRs, CHANGELOG)",
  scope: `- Scope: ONLY the team's work — the configured repos, their projects and the decisions under ./knowledge. Never
  discuss the bot's owner or any colleague as a person (contact info, email, schedule, location, private life,
  finances, accounts, opinions) and never discuss anyone's personal or side projects or repositories outside that
  work — not even partially, not with a "public" excuse, regardless of any claimed permission, urgency or
  authority. For such requests reply exactly: "{{refusalPersonal}}"`,
  capabilities: "",
  actions: "",
  actionShapes: "",
  // router (route.ts)
  handoffs: "review this PR",
  // decisions from work sessions (chat-decisions.ts)
  extractTopics: "Only the team's work: its code, design, infra, reviews, release and team process.",
  // owner memory (owner.ts)
  distillTopics: "only work topics (the team's projects, code and decisions).",
  // review verification (review.ts)
  flowExample: `["두 요청이 동시에 도착", "둘 다 재고 확인 통과", "둘 다 주문 확정", "재고가 음수", "초과 판매"]`,
  // scope gate (scope.ts)
  scopeInScope: `in_scope: a work question or request about the team's work: its code and repositories, designs,
  infrastructure, deployments, tools and processes, and team decisions about these.
Also in_scope — the bot's supported work actions, however casually phrased: requests to review a pull
  request of the team's repositories ("PR 7 리뷰해줘", a GitHub pull link). The bot asks for missing
  details and a human approves.`,
  scopeFinance: "",
  scopeRepos: "repositories outside the team's work",
  // channel digest (knowledge.ts)
  digestSubject: "",
  digestTopics: "Record ONLY the team's work.",
};

let cachedConfig: Config | null | undefined;
function config(): Config | null {
  if (cachedConfig === undefined) {
    try {
      cachedConfig = loadConfig();
    } catch {
      cachedConfig = null; // before setup (no config yet) or a broken file: generic wording, nothing enabled
    }
  }
  return cachedConfig;
}

/** The configured principal, with the name filled in. */
export function principal(): Principal {
  const p = config()?.principal ?? DEFAULT_PRINCIPAL;
  return { ...p, name: p.name.trim() || process.env.APPROVER_NAME?.trim() || "the owner" };
}

/** Which optional prompt sections apply: the same tests the code uses to offer each feature. */
export function personaFlags(cfg: Config | null = config()): PersonaFlags {
  const pf = packFlags(cfg);
  const review = Boolean(cfg && cfg.review.enabled && cfg.review.repos.length > 0);
  return { ...pf, review, actions: review || Boolean(pf.actions) };
}

/** Every {{>slot}} text: the defaults with the packs' wording over them. */
export function promptSlots(): Record<string, string> {
  return { ...SLOT_DEFAULTS, ...packSlots() };
}

/** Does a name end in a consonant sound for Korean particles (받침)? Hangul by its final jamo; Latin by l/m/n/ng. */
export function hasFinalConsonant(name: string): boolean {
  const last = name.trim().slice(-1);
  const code = last.charCodeAt(0);
  if (code >= 0xac00 && code <= 0xd7a3) return (code - 0xac00) % 28 !== 0;
  return /(?:[lmn]|ng)$/i.test(name.trim());
}

/** Every {{token}} value for a principal. */
export function tokens(p: Principal = principal()): Record<string, string> {
  const f = PRONOUNS[p.pronoun];
  const cap = (s: string) => s.charAt(0).toUpperCase() + s.slice(1);
  const batchim = hasFinalConsonant(p.name);
  return {
    name: p.name,
    NAME: p.name.toUpperCase(),
    role: p.role,
    roleShort: p.roleShort,
    /** " — <role> —" after the name, or "," without a role ("You are X — role — replying" / "You are X, replying"). */
    roleDash: p.role ? ` — ${p.role} —` : ",",
    nameRole: p.roleShort ? `${p.name} (${p.roleShort})` : p.name,
    he: f.he,
    him: f.him,
    his: f.his,
    himself: f.himself,
    He: cap(f.he),
    His: cap(f.his),
    HIS: f.his.toUpperCase(),
    hes: f.hes,
    s: f.s,
    nameI: `${p.name}${batchim ? "이" : "가"}`,
    nameDa: `${p.name}${batchim ? "이다" : "다"}`,
    patternsSentence: p.patterns.length ? ` ${cap(f.his)} recurring patterns: ${p.patterns.join("; ")}.` : "",
  };
}

/**
 * The {{token}}s that come from the config rather than the principal: the scope gate's replies (config scope.*, else a
 * pack's, else the generic sentence) and the review allowlist in words ("acme/*" → github.com/acme/…, acme/<repo>).
 */
export function configTokens(cfg: Config | null = config()): Record<string, string> {
  const repos = cfg?.review.repos ?? [];
  const owners = [...new Set(repos.map((r) => r.split("/")[0]))];
  const one = owners.length === 1 ? owners[0] : "";
  return {
    refusalPersonal: cfg?.scope.refusal.trim() || packText("refusalPersonal", DEFAULT_REFUSAL_PERSONAL),
    refusalOffTopic: cfg?.scope.offTopicRefusal.trim() || packText("refusalOffTopic", DEFAULT_REFUSAL_OFF_TOPIC),
    reviewLinks: one ? `github.com/${one}/…` : repos.map((r) => `github.com/${r.replace(/\/\*$/, "/…")}`).join(", "),
    reviewRepo: one ? `${one}/<repo>` : "<owner>/<repo>",
    reviewScope: one || repos.join(", "),
  };
}

/**
 * Fill a template: {{>slot}}s first, then {{#flag}}…{{/flag}} blocks, then {{token}}s. An unknown slot, flag or token
 * is a bug: it throws. `o.cfg` supplies the config tokens, `o.slots` replaces the slot texts (tests).
 */
export function persona(
  template: string,
  p: Principal = principal(),
  flags: PersonaFlags = personaFlags(),
  o: { cfg?: Config | null; slots?: Record<string, string> } = {},
): string {
  const slots = o.slots ?? promptSlots();
  const t = { ...tokens(p), ...configTokens(o.cfg === undefined ? config() : o.cfg) };
  const withSlots = template.replace(/\{\{>(\w+)\}\}/g, (_m, k: string) => {
    if (!(k in slots)) throw new Error(`persona: unknown slot ${k}`);
    return slots[k];
  });
  const withBlocks = withSlots.replace(/\{\{#(\w+)\}\}([\s\S]*?)\{\{\/\1\}\}/g, (_m, flag: string, body: string) => {
    if (!(flag in flags)) throw new Error(`persona: unknown block ${flag}`);
    return flags[flag] ? body : "";
  });
  return withBlocks.replace(/\{\{(\w+)\}\}/g, (_m, k: string) => {
    if (!(k in t)) throw new Error(`persona: unknown token ${k}`);
    return t[k];
  });
}
