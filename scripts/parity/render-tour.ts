/**
 * Agent A (renderers): review-tour.ts — buildTour (the step model, as JSON) and renderTour (the page, byte for byte)
 * for several PR shapes, plus the pure helpers (parseDiff, hunkAround, declName, changedMethods, enclosing, isTestPath,
 * esc, inline). Each scenario's git is a plain function; every call it answers is recorded into the input, so the Swift
 * side replays exactly the same answers (and fails on a call TS never made). Small fake assets stand in for highlight.js.
 * Public only.
 */
import type { ParityContext } from "../export-parity.ts";

type GitCall = { args: string[]; out?: string; throw?: string };
type Sev = "blocking" | "major" | "minor";

const EVIL = `</script><script>alert(1)</script><img src=x onerror=alert(2)>"'&`;
const ASSETS = { hljs: "window.hljs={getLanguage:function(){return null}};/* </script><SCRIPT>x</Script > */", license: "BSD-3 test </scrIPT> `x` ${y}" };

const F = (severity: Sev, path: string, line?: number, extra: Record<string, unknown> = {}) => ({
  path,
  ...(line === undefined ? {} : { line }),
  severity,
  titleKo: `${severity} ${path}:${line} ${EVIL}`,
  bodyEn: "",
  whyKo: `why ${EVIL}`,
  fixKo: "fix it",
  flowKo: ["a", "b"],
  inline: true,
  ...extra,
});
const R = (findings: unknown[], o: Record<string, unknown> = {}) => ({
  pr: { title: `PR ${EVIL}`, url: "https://github.com/example-org/x/pull/7", author: "x", headSha: "head0000000", base: "main", additions: 2, deletions: 4, isDraft: false, files: [] },
  summaryKo: `summary ${EVIL}`,
  summaryEn: "",
  findings,
  dropped: [{ titleKo: `dropped ${EVIL}`, reasonKo: "already said `code`", alreadyRaised: true }],
  approveBlockers: [],
  stats: { agyOk: true, agyCandidates: 0, codeReviewOk: true, truncated: false, minutes: 1 },
  reviewedAt: Date.UTC(2026, 0, 2, 3, 4),
  ...o,
});

// ---- scenario 1: the TS test's fixture
const DIFF = ["diff --git a/src/app/service.ts b/src/app/service.ts", "--- a/src/app/service.ts", "+++ b/src/app/service.ts", "@@ -1,4 +1,6 @@", " function load() {", `+  const x = "${EVIL}";`, "+  call();", "   keep();", "-  old();", "   end();", " }"].join("\n");
const testGit = (args: string[]) => {
  if (args[0] === "merge-base") return "mb\n";
  if (args[0] === "diff" && args[1] === "--numstat") return "2\t1\tsrc/app/service.ts\n0\t3\tsrc/app/old.ts\n";
  if (args[0] === "diff") return args.at(-1) === "src/app/service.ts" ? DIFF : "";
  if (args[0] === "show") return Array.from({ length: 60 }, (_, i) => `line ${i + 1} ${i === 39 ? EVIL : ""}`).join("\n");
  throw new Error(`unexpected git ${args.join(" ")}`);
};

// ---- scenario 3: a big PR (folders, methods, tests, deletions, binaries, a file gone at head)
const bigFiles: [string, number, number][] = [
  ["src/core/orders.ts", 40, 12],
  ["src/core/payments.ts", 30, 2],
  ["src/core/util.ts", 5, 5],
  ["src/api/routes.ts", 22, 0],
  ["src/api/handlers.go", 18, 4],
  ["crates/engine/src/lib.rs", 50, 10],
  ["crates/engine/src/fee.rs", 7, 1],
  ["scripts/deploy.sh", 3, 1],
  ["scripts/migrate.py", 9, 0],
  ["contracts/Box.sol", 12, 6],
  ["README.md", 4, 1],
  ["package.json", 1, 1],
  ["examples/web-console/index.ts", 0, 80],
  ["examples/web-console/app.tsx", 0, 120],
  ["examples/web-console/style.css", 0, 30],
  ["src/core/orders.test.ts", 25, 3],
  ["test/unit/payments.spec.ts", 10, 0],
  ["tests/e2e/flow.ts", 0, 9],
  ["assets/logo.png", Number.NaN, Number.NaN],
  ["lib/a.ts", 2, 0],
  ["lib/b.ts", 2, 0],
  ["lib/c.ts", 2, 0],
  ["lib/d.ts", 2, 0],
];
const numstat = bigFiles.map(([p, a, d]) => `${Number.isNaN(a) ? "-" : a}\t${Number.isNaN(d) ? "-" : d}\t${p}`).join("\n") + "\n";
const methodsDiff = (p: string, names: string[], removed: string[] = []) =>
  [`diff --git a/${p} b/${p}`, `--- a/${p}`, `+++ b/${p}`, "@@ -1,0 +1,2 @@ export class Holder {", ...names.map((n) => `+export function ${n}() {`), ...removed.map((n) => `-function ${n}() {`)].join("\n");
const bigU0 = [
  methodsDiff("src/core/orders.ts", ["placeOrder", "cancelOrder", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8"], ["legacyOrder"]),
  methodsDiff("src/core/payments.ts", ["charge"], ["refund", "charge"]),
  methodsDiff("src/core/util.ts", ["fmt"]),
  methodsDiff("src/api/routes.ts", ["route"]),
  ["diff --git a/src/api/handlers.go b/src/api/handlers.go", "@@ -3,0 +4,3 @@ func (s *Server) Serve() {", "+func (h *Handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {"].join("\n"),
  ["diff --git a/crates/engine/src/lib.rs b/crates/engine/src/lib.rs", "@@ -1 +1 @@ impl<T> Engine for Core<T> {", "+pub(crate) async fn run_batch(&self) -> Result<()> {", "-pub struct Old;"].join("\n"),
  methodsDiff("crates/engine/src/fee.rs", []),
  ["diff --git a/scripts/migrate.py b/scripts/migrate.py", "@@ -0,0 +1 @@", "+async def migrate(db):"].join("\n"),
  ["diff --git a/contracts/Box.sol b/contracts/Box.sol", "@@ -5,1 +5,1 @@ contract Box {", "+    function store(uint amount) external {"].join("\n"),
  methodsDiff("src/core/orders.test.ts", ["helper"]),
  methodsDiff("lib/a.ts", ["la"]),
  methodsDiff("lib/b.ts", ["lb"]),
  methodsDiff("lib/c.ts", ["lc"]),
  methodsDiff("lib/d.ts", ["ld"]),
].join("\n");
const ordersHead = [
  "export class OrderService {",
  "  private items = [];",
  "  async placeOrder(id: string): Promise<void> {",
  "    const read = async (at) => {",
  "      const rows = await x();",
  "    };",
  "    if (id) {",
  "      return;",
  "    }",
  "  }",
  ...Array.from({ length: 30 }, (_, i) => `  // filler ${i}`),
  "  cancelOrder() {",
  "    this.items = [];",
  "  }",
  "}",
].join("\n");
const longHunk = ["@@ -1,200 +1,200 @@ fn main() {", ...Array.from({ length: 200 }, (_, i) => (i % 3 === 0 ? `+added ${i}` : i % 3 === 1 ? `-removed ${i}` : ` context ${i}`))].join("\n");
const bigGit = (args: string[]): string => {
  const [cmd] = args;
  if (cmd === "merge-base") return "mb-big\n";
  if (cmd === "diff" && args[1] === "--numstat") return numstat;
  if (cmd === "diff" && args.includes("-U0")) return bigU0;
  if (cmd === "diff") {
    const p = args.at(-1);
    if (p === "src/core/orders.ts") return ["diff --git a/src/core/orders.ts b/src/core/orders.ts", "@@ -1,3 +1,4 @@ export class OrderService {", " export class OrderService {", "+  private items = [];", "   async placeOrder(id: string): Promise<void> {", "-  old();", "\\ No newline at end of file"].join("\n");
    if (p === "crates/engine/src/lib.rs") return longHunk;
    if (p === "src/api/handlers.go") return "@@ -10 +10,2 @@\r\n+func x() {}\r\n ctx\r\n";
    return "";
  }
  if (cmd === "show") {
    if (args[1] === "head0000000:src/core/orders.ts") return ordersHead;
    if (args[1] === "head0000000:examples/web-console/index.ts") throw new Error("fatal: path 'examples/web-console/index.ts' does not exist in 'head0000000'");
    return Array.from({ length: 20 }, (_, i) => `l${i + 1}`).join("\n");
  }
  throw new Error(`unexpected git ${args.join(" ")}`);
};

// ---- scenario 5: ordering ties broken by localeCompare (then line)
const sortGit = (args: string[]): string => {
  if (args[0] === "merge-base") return "  mb-sort  \n";
  if (args[0] === "diff" && args[1] === "--numstat") return "1\t0\tsrc/B.ts\n1\t0\tsrc/a.ts\n";
  if (args[0] === "diff" && args.includes("-U0")) throw new Error("diff failed");
  if (args[0] === "diff") return "";
  if (args[0] === "show") return "x";
  throw new Error(`unexpected git ${args.join(" ")}`);
};
const sortPaths = ["src/B.ts", "src/a.ts", "src/_x.ts", "src/a-b.ts", "src/a_b.ts", "src/ä.ts", "src/한.ts", "src/a.ts", "Src/a.ts", "src/a10.ts", "src/a2.ts"];

const recording = (git: (a: string[]) => string, calls: GitCall[]) => (args: string[]) => {
  try {
    const out = git(args);
    calls.push({ args: [...args], out });
    return out;
  } catch (e) {
    calls.push({ args: [...args], throw: (e as Error).message });
    throw e;
  }
};

export default async (v: ParityContext) => {
  if (v.mode !== "public") return;
  const T = await import("../../src/review-tour.ts");

  const scenarios: [string, { repo: string; number: number }, unknown, string, (a: string[]) => string][] = [
    ["test fixture: 4 findings", { repo: "example-org/x", number: 7 }, R([F("minor", "src/app/old.ts", 5), F("blocking", "src/app/service.ts", 40), F("major", "src/app/service.ts", 2), F("blocking", "src/app/service.ts", 2)]), "base0", testGit],
    ["test fixture: zero findings", { repo: "example-org/x", number: 8 }, R([]), "base0", testGit],
    ["test fixture: html case", { repo: "example-org/x", number: 7 }, R([F("major", "src/app/service.ts", 2), F("minor", "src/app/service.ts", 40)]), "base0", testGit],
    [
      "big PR",
      { repo: "a/b/c", number: 1234 },
      R(
        [
          F("major", "src/core/orders.ts", 5, { flowKo: ["요청 `id`", "검증 없음", "중복 주문"], fixKo: undefined }),
          F("blocking", "src/core/orders.ts", 42, { flowKo: [] }),
          F("minor", "crates/engine/src/lib.rs", undefined, { titleKo: "no line `fn run_batch`" }),
          F("minor", "crates/engine/src/lib.rs", 0),
          F("major", "examples/web-console/index.ts", 3),
          F("blocking", "src/api/handlers.go", 11),
          F("minor", "src/core/orders.test.ts", 2),
        ],
        { approveBlockers: ["CI", "<x>"], dropped: [], reviewedAt: Date.UTC(2026, 11, 31, 15, 30) },
      ),
      "base-big",
      bigGit,
    ],
    ["big PR, zero findings", { repo: "noslash", number: 1 }, R([], { dropped: [], reviewedAt: 0 }), "base-big", bigGit],
    ["sort ties", { repo: "o/", number: 2 }, R(sortPaths.map((p, i) => F(i % 2 ? "minor" : "minor", p, i === 7 ? undefined : 9 - i)), { pr: { ...R([]).pr, headSha: "short" } }), "b", sortGit],
    ["merge-base fails", { repo: "o/r", number: 3 }, R([F("major", "x.ts", 1)]), "gone", (args) => {
      if (args[0] === "merge-base") throw new Error("Command failed: git merge-base gone head0000000\nfatal: Not a valid object name gone");
      return "";
    }],
  ];
  for (const [name, job, result, base, git] of scenarios) {
    const calls: GitCall[] = [];
    let tour: unknown;
    const out = v.attempt(() => {
      tour = T.buildTour(job, result as never, base, recording(git, calls));
      return JSON.parse(JSON.stringify(tour));
    });
    const html = tour ? T.renderTour(tour as never, ASSETS) : null;
    v.add("render-tour", "buildTour", { name, job, result: result as never, base, git: calls as never, assets: ASSETS }, { tour: out, html });
  }

  // ---- pure helpers
  const diffs = [
    DIFF,
    "@@ -1 +1 @@\n-a\n+b",
    "no hunk yet\n+ignored\n@@ -5,2 +7,3 @@ ctx\n x\n+y\n\\ No newline at end of file\n z\n-w\n@@ -20 +30 @@\n+q",
    "@@ -1,2 +1,2 @@\r\n a\r\n-b\r\n+c\r\n",
    "",
  ];
  for (const d of diffs) v.add("render-tour", "parseDiff", { diff: d }, T.parseDiff(d) as never);
  const rows = T.parseDiff(diffs[2]);
  for (const line of [7, 8, 9, 30, 31, 1, 0]) v.add("render-tour", "hunkAround", { diff: diffs[2], line }, T.hunkAround(rows, line) as never);
  const long = T.parseDiff(longHunk);
  for (const line of [1, 50, 120, 199]) v.add("render-tour", "hunkAround", { diff: longHunk, line }, T.hunkAround(long, line) as never);

  const decls = [
    "  async #loadItems(",
    "export class OrderService {",
    "pub async fn place_order(&self, id: &str) -> Result<()> {",
    "    const read = async (at: readonly number[]) => {",
    '  it("returns the items of an order", async () => {',
    "    expect(x).toEqual({",
    "  if (shown[first]) {",
    "export default async function* gen() {",
    "function 함수() {",
    "fn café() {",
    "function $dollar_1() {",
    "const f = (a: number): string => a",
    "let g = x => x",
    "pub(crate) const unsafe fn raw() {}",
    "func (s *Server) Serve(w http.ResponseWriter) {",
    "async def handler(req):",
    "  public static async getThing<T>(id: string): Promise<T> {",
    "  private readonly helper(",
    "  #priv<T>(x)",
    "abstract class Base {",
    "pub(super) struct Point {",
    "enum Color {",
    "trait Shape {",
    "impl<T: Clone> Display for Wrapper<T> {",
    "impl Engine {",
    "  constructor(private x: number) {",
    "  return foo(bar) {",
    `function ${"x".repeat(80)}() {`,
    "  get value(): number {",
    "interface Foo {",
    "\tfunction tabbed() {",
    "",
  ];
  for (const line of decls) v.add("render-tour", "declName", { line }, T.declName(line) ?? null);

  const cm = [
    ["diff --git a/a.ts b/a.ts", "@@ -1,2 +1,2 @@ export class A {", "-function gone() {", "+function fresh() {"].join("\n"),
    bigU0,
    ["@@ -1 +1 @@ function orphan() {", "+function x() {}", "diff --git a/p q.ts b/p q.ts", "--- a/p q.ts", "+++ b/p q.ts", "@@ -1 +1 @@", "-function same() {", "+function same() {", "-function only() {", "diff --git a/x b/x", "@@ -1 +1 @@ if (x) {"].join("\n"),
  ];
  for (const d of cm) v.add("render-tour", "changedMethods", { diff: d }, [...T.changedMethods(d)] as never);

  const file = ["export class OrderService {", "  async #loadItems(", "    orderId: string,", "  ): Promise<Item[]> {", "    const read = async (at) => {", "      const rows = await x()", "    }", "  }", "}"];
  const head = ordersHead.split("\n");
  for (const [lines, line] of [[file, 6], [file, 1], [file, 0], [file, 99], [head, 5], [head, 8], [head, 42], [head, 44], [["fn top() {", "  let x = 1;"], 2], [["  indented() {", "body"], 2]] as [string[], number][])
    v.add("render-tour", "enclosing", { lines, line }, T.enclosing(lines, line) ?? null);

  for (const p of ["apps/x/test/unit/a.test.ts", "src/a.spec.ts", "src/latest.ts", "tests/a.ts", "__tests__/x.js", "src/test.ts", "a_test.go", "x-spec.rb", "contest/a.ts", "src/a.test.", "test", "a/test/b"])
    v.add("render-tour", "isTestPath", { path: p }, T.isTestPath(p));

  for (const s of [EVIL, "`a` and `b<c>`", "``", "`" + "x".repeat(200) + "`", "`" + "x".repeat(201) + "`", "`a\nb`", "a & `&` &amp;", null, 42, "😀 `😀`"])
    v.add("render-tour", "inline", { s }, { esc: T.esc(s), inline: T.inline(s) });
};
