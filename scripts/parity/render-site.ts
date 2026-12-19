/**
 * Agent A (renderers): site.ts renderSite — the whole page, byte for byte. Everything renderSite reads besides its
 * arguments is in the input: the principal's name/nameI (persona tokens), the pack texts (none here) and the time zone
 * (dates are local-time getters). Also JS toFixed(1) for the board's bar widths. Public only.
 */
import type { ParityContext } from "../export-parity.ts";

const EVIL = `</script><script>alert(1)</script><img src=x onerror=alert(2)>"'&`;
const T0 = Date.UTC(2026, 0, 2, 14, 59, 30); // 23:59 KST: the local date differs from the UTC one
const T1 = Date.UTC(2026, 5, 30, 15, 0, 0); // 00:00 KST on Jul 1

type Sev = "blocking" | "major" | "minor";
const finding = (severity: Sev, path: string, line: number | undefined, extra: Record<string, unknown> = {}) => ({
  path,
  ...(line === undefined ? {} : { line }),
  severity,
  titleKo: `${severity} ${path} ${EVIL}`,
  bodyEn: "body",
  whyKo: `why ${EVIL}`,
  inline: true,
  ...extra,
});
const result = (o: Record<string, unknown>) => ({
  pr: { title: `PR ${EVIL}`, url: "https://github.com/example-org/example-repo/pull/7", author: "dev<1>", headSha: "0123456789abcdef", base: "main", additions: 12, deletions: 3, isDraft: false, files: [] },
  summaryKo: `요약 ${EVIL}`,
  summaryEn: "",
  findings: [],
  dropped: [],
  approveBlockers: [],
  stats: { agyOk: true, agyCandidates: 1, codeReviewOk: true, truncated: false, minutes: 2 },
  reviewedAt: T1,
  ...o,
});

export default async (v: ParityContext) => {
  if (v.mode !== "public") return;
  const { renderSite } = await import("../../src/site.ts");
  const { tokens } = await import("../../src/persona.ts");
  const t = tokens();
  const principal = { name: t.name, nameI: t.nameI };

  const sixteen = [finding("blocking", "a.ts", 1), ...[2, 3, 4, 5, 6].map((n) => finding("major", `m${n}.ts`, n)), ...Array.from({ length: 10 }, (_, i) => finding("minor", `n${i}.ts`, i + 1))];
  const mixed = [
    {
      repo: "example-org/example-repo",
      number: 7,
      status: "posted",
      githubUrl: `https://github.com/example-org/example-repo/pull/7#review-"1"`,
      result: result({
        findings: [
          finding("blocking", "src/app/service.ts", 40, { flowKo: ["  요청이 들어옴 ", "", "검증을 건너뜀", `${EVIL}`, "   "], fixKo: `fix ${EVIL}` }),
          finding("major", "src/a b/<x>.ts", undefined, { flowKo: ["only one"] }),
          finding("minor", "lib/z.rs", 0, { fixKo: "", flowKo: ["1", "2", "3", "4", "5", "6", "7"] }),
        ],
        dropped: [
          { titleKo: `raised ${EVIL}`, reasonKo: "already said", alreadyRaised: true },
          { titleKo: "not real", reasonKo: `nit ${EVIL}`, alreadyRaised: false },
          { titleKo: "no flag", reasonKo: "pre-existing" },
        ],
        resolved: [{ titleKo: `fixed ${EVIL}`, howKo: "guard added" }],
      }),
    },
    { repo: "a/b/c", number: 0, status: "awaiting_approval", result: result({ approveBlockers: ["CI 실패", `<b>${EVIL}`], resolved: [], reviewedAt: T1 }) },
    { repo: "noslash", number: 12, status: "expired", githubUrl: "", result: result({ dropped: [{ titleKo: "open", reasonKo: "still there", alreadyRaised: true }], reviewedAt: T0 }) },
    { repo: "o/", number: 5, status: "not_posted", result: result({ reviewedAt: T0 - 1 }) },
    { repo: "ORG/My  Repo!!", number: 99, status: "posted", githubUrl: "https://github.com/ORG/x/pull/99", result: result({ pr: { ...result({}).pr, headSha: "abc", additions: 0, deletions: 1000000 }, reviewedAt: T1 + 5 }) },
    { repo: "example-org/big", number: 16, status: "failed", result: result({ findings: sixteen, reviewedAt: T0 + 1 }) },
    { repo: "example-org/queued", number: 3, status: "rejected", result: result({ findings: [finding("major", "x.go", 3)], approveBlockers: ["ignored when findings exist"], reviewedAt: T1 }) },
  ];
  const cases: [string, unknown[], number, string][] = [
    ["empty", [], T1, "UTC"],
    ["mixed UTC", mixed, T1 + 3600_000, "UTC"],
    ["mixed Seoul", mixed, T0, "Asia/Seoul"],
    ["mixed Los Angeles", mixed, T0, "America/Los_Angeles"],
    ["one clean", [mixed[3]], T0, "Asia/Kolkata"],
  ];
  const tz = process.env.TZ;
  try {
    for (const [name, entries, updatedAt, zone] of cases) {
      process.env.TZ = zone;
      v.add("render-site", "renderSite", { name, entries: entries as never, updatedAt, tz: zone, principal, texts: {} }, v.attempt(() => renderSite(entries as never, updatedAt)));
    }
  } finally {
    process.env.TZ = tz;
  }

  // The board's bar widths: `${Math.max(0, (n / max) * 100).toFixed(1)}%` (site.ts boardRow). Exact ties (6.25, 1.25,
  // 0.25: JS rounds them up, printf to even) come from max = 16, 80, 400.
  const width = (n: number, max: number) => `${Math.max(0, (n / max) * 100).toFixed(1)}%`;
  for (let max = 1; max <= 24; max++) for (let n = 0; n <= max; n++) v.add("render-site", "toFixed1", { n, max }, width(n, max));
  for (const [n, max] of [[1, 80], [3, 80], [7, 80], [1, 400], [3, 400], [7, 400], [1, 2000], [1, 3], [2, 3]]) v.add("render-site", "toFixed1", { n, max }, width(n, max));
};
