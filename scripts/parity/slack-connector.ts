/**
 * Agent B vectors (public): the claude.ai connector transport — mcpfetch.ts (searchChannels, searchOwnerMessages,
 * readMessage, readThread, readRecent, getReactions) and poster.ts postViaMcp. A recording `claude` shim is put first
 * on PATH (restored after): it records argv, stdin, its working directory and SEND_GUARD_VERIFY, and replies with a
 * canned stdout. Each vector holds the normalised argv (v.normalizeArgv: the --settings hook → "<hook:send>"), the
 * prompt exactly as piped in, the cwd relative to the state dir, and the result (messages / ts / the error message).
 * Swift: SlackMeSlackTests/ConnectorVectorTests runs ConnectorReader / ConnectorPoster against StubCLI.
 */
import fs from "node:fs";
import path from "node:path";
import type { Json, ParityContext } from "../export-parity.ts";

export default async (v: ParityContext): Promise<void> => {
  if (v.mode !== "public") return;
  const dir = path.join(v.stateDir, "slack-stub");
  const bin = path.join(dir, "bin");
  const rec = path.join(dir, "rec");
  fs.mkdirSync(bin, { recursive: true });
  fs.mkdirSync(rec, { recursive: true });
  const q = (s: string) => `'${s.replace(/'/g, `'\\''`)}'`;
  fs.writeFileSync(
    path.join(bin, "claude"),
    [
      "#!/bin/sh",
      `rec=${q(rec)}`,
      `for a in "$@"; do printf '%s\\0' "$a"; done > "$rec/argv"`,
      `cat > "$rec/stdin"`,
      `pwd -P > "$rec/cwd"`,
      `printf '%s' "\${SEND_GUARD_VERIFY-<unset>}" > "$rec/verify"`,
      `cat "$rec/reply"`,
      "",
    ].join("\n"),
    { mode: 0o755 },
  );
  const realState = fs.realpathSync(v.stateDir);
  const savedPath = process.env.PATH;
  process.env.PATH = `${bin}:${savedPath ?? ""}`;
  try {
    await vectors(v, rec, realState);
  } finally {
    process.env.PATH = savedPath;
    fs.rmSync(dir, { recursive: true, force: true });
    fs.rmSync(path.join(v.stateDir, "outbox.json"), { force: true });
    fs.rmSync(path.join(v.stateDir, "mcp"), { recursive: true, force: true });
  }
};

async function vectors(v: ParityContext, rec: string, realState: string): Promise<void> {
  const M = await import("../../src/mcpfetch.ts");
  const P = await import("../../src/poster.ts");

  const result = (text: string) => JSON.stringify({ type: "result", subtype: "success", is_error: false, result: text, total_cost_usd: 0.001 });
  const call = async (fn: string, args: Json, reply: string, f: () => Promise<unknown>) => {
    for (const x of ["argv", "stdin", "cwd", "verify"]) fs.rmSync(path.join(rec, x), { force: true });
    fs.writeFileSync(path.join(rec, "reply"), reply);
    let output: Json;
    try {
      const r = await f();
      output = { ok: (r === undefined ? null : r) as Json };
    } catch (e) {
      output = { error: (e as Error).message, name: (e as Error).name };
    }
    const argv = fs.existsSync(path.join(rec, "argv")) ? fs.readFileSync(path.join(rec, "argv"), "utf8").split("\0").slice(0, -1) : null;
    v.add("slack-connector", fn, { args, reply }, {
      ...(output as Record<string, Json>),
      argv: argv && v.normalizeArgv(argv),
      stdin: fs.existsSync(path.join(rec, "stdin")) ? fs.readFileSync(path.join(rec, "stdin"), "utf8") : null,
      cwd: fs.existsSync(path.join(rec, "cwd")) ? path.relative(realState, fs.readFileSync(path.join(rec, "cwd"), "utf8").trim()) : null,
      verify: fs.existsSync(path.join(rec, "verify")) ? fs.readFileSync(path.join(rec, "verify"), "utf8") : null,
    });
  };
  /** FetchedMessage with threadTs spelled out (JSON drops undefined). */
  const msgs = (list: { threadTs?: string }[]) => list.map((m) => ({ ...m, threadTs: m.threadTs ?? null }));

  const link = (ch: string, ts: string, thread?: string) => `https://example.slack.com/archives/${ch}/p${ts.replace(".", "")}${thread ? `?thread_ts=${thread}&cid=${ch}` : ""}`;
  const m = (o: Record<string, unknown>) => o;
  const searchReply = result(
    "Here you go:\n" +
      JSON.stringify({
        messages: [
          m({ ts: "1700000300.000300", thread_ts: null, user: "U0FAKEUSER2", user_name: "kim", text: "> 두 번째\n> 줄", permalink: link("C0FAKECHAN2", "1700000300.000300") }),
          m({ ts: "1700000100.000100", user: "U0FAKEUSER1", user_name: "lee", text: "<@U0FAKEOWNER|alex> 질문", permalink: link("C0FAKECHAN1", "1700000100.000100") }),
          m({ ts: "1700000200.000200", thread_ts: "1700000100.000100", user: "U0FAKEUSER1", text: "reply, model kept thread_ts", permalink: link("C0FAKECHAN1", "1700000200.000200") }),
          m({ ts: "1700000250.000250", user: "U0FAKEUSER1", text: "reply, thread_ts only in the link", permalink: link("C0FAKECHAN1", "1700000250.000250", "1700000100.000100") }),
          m({ ts: "1700000260.000260", thread_ts: "1700000260.000260", text: "thread_ts equals ts", permalink: link("C0FAKECHAN1", "1700000260.000260") }),
          m({ ts: "1700000400.000400", user: "U0FAKEUSER3", text: "not allowlisted", permalink: link("C0FAKEOTHR1", "1700000400.000400") }),
          m({ ts: "1700000500.000500", user: "U0FAKEUSER3", text: "DM", permalink: link("D0FAKEDM123", "1700000500.000500") }),
          m({ ts: "1700000600.000600", user: "U0FAKEUSER3", text: "ts not in its link", permalink: link("C0FAKECHAN1", "1700000699.000699") }),
          m({ ts: "1700000700.000700", user: "U0FAKEUSER3", text: "no link" }),
          m({ ts: "1700000150.000150", user: "U0FAKEUSER1", text: ">quoted no space\n\n> second", permalink: link("C0FAKECHAN1", "1700000150.000150"), extra: "dropped" }),
        ],
      }) +
      "\nDone.",
  );
  const channels = ["C0FAKECHAN1", "C0FAKECHAN2"];
  for (const [dms, reply] of [[false, searchReply], [true, searchReply]] as [boolean, string][])
    await call("searchChannels", { channels, after: "2026-01-14", model: "haiku", dms }, reply, async () => msgs(await M.searchChannels(channels, "2026-01-14", "haiku", { dms })));
  const failures: [string, string][] = [
    ["is_error", JSON.stringify({ type: "result", is_error: true, result: "connector unavailable" })],
    ["is_error without result", JSON.stringify({ type: "result", is_error: true })],
    ["not JSON", "oops, no json\n"],
    ["empty", ""],
    ["null line", "null\n"],
    ["noise then result", `warming up\n${result('{"messages":[]}')}\n`],
    ["no JSON in the text", result("no messages today")],
    ["broken JSON in the text", result('{"messages": [}')],
    ["zod: bad ts, null user", result(JSON.stringify({ messages: [{ ts: "bad", user: null }, { ts: 5 }, 7] }))],
    ["zod: thread_ts a number", result(JSON.stringify({ messages: [{ ts: "1.2", thread_ts: 3 }] }))],
    ["zod: messages missing", result('{"other":[]}')],
    ["result null", JSON.stringify({ type: "result", is_error: false, result: null })],
  ];
  for (const [name, reply] of failures)
    await call("searchChannels", { name, channels: ["C0FAKECHAN1"], after: "2026-01-14", model: "haiku", dms: false }, reply, async () => msgs(await M.searchChannels(["C0FAKECHAN1"], "2026-01-14", "haiku")));
  await call("searchChannels", { channels: [], after: "2026-01-14", model: "sonnet", dms: true }, result('{"messages":[]}'), async () => msgs(await M.searchChannels([], "2026-01-14", "sonnet", { dms: true })));

  const ownerReply = result(
    JSON.stringify({
      messages: [
        m({ ts: "1700000100.000100", user: "U0FAKEOWNER", user_name: "alex", text: "> 제 답", permalink: link("C0FAKECHAN1", "1700000100.000100", "1700000000.000001") }),
        m({ ts: "1700000200.000200", user: "U0FAKEUSER1", text: "someone else", permalink: link("C0FAKECHAN1", "1700000200.000200") }),
        m({ ts: "1700000300.000300", user: "U0FAKEOWNER", text: "other channel", permalink: link("C0FAKEOTHR1", "1700000300.000300") }),
        m({ ts: "1700000050.000050", user: "U0FAKEOWNER", text: "earlier, top-level", permalink: link("C0FAKECHAN2", "1700000050.000050") }),
      ],
    }),
  );
  await call("searchOwnerMessages", { channels, owner: "U0FAKEOWNER", after: "2026-01-01", model: "haiku" }, ownerReply, async () =>
    msgs(await M.searchOwnerMessages(channels, "U0FAKEOWNER", "2026-01-01", "haiku")));

  const channelReply = result(
    JSON.stringify({
      messages: [
        m({ ts: "1700000000.000100", thread_ts: "1700000000.000100", user: "U0FAKEUSER1", user_name: "lee", text: "> the one", permalink: "" }),
        m({ ts: "1700000000.000200", thread_ts: null, user: "U0FAKEUSER2", text: "next", permalink: "" }),
        m({ ts: "1699999999.000900", thread_ts: "1699999990.000001", user: "U0FAKEUSER2", text: "a reply listed", permalink: "" }),
      ],
    }),
  );
  for (const ts of ["1700000000.000100", "1700000000.000300"])
    await call("readMessage", { channel: "C0FAKECHAN1", ts, model: "haiku" }, channelReply, async () => {
      const r = await M.readMessage("C0FAKECHAN1", ts, "haiku");
      return r ? msgs([r])[0] : undefined;
    });
  await call("readMessage", { channel: "D0FAKEDM123", ts: "x.5", model: "haiku" }, result('{"messages":[]}'), async () => {
    const r = await M.readMessage("D0FAKEDM123", "x.5", "haiku");
    return r ? msgs([r])[0] : undefined;
  });
  await call("readThread", { channel: "C0FAKECHAN1", threadTs: "1700000000.000100", model: "haiku" }, channelReply, async () =>
    msgs(await M.readThread("C0FAKECHAN1", "1700000000.000100", "haiku")));
  await call("readRecent", { channel: "D0FAKEDM123", limit: 12, model: "haiku" }, channelReply, async () => msgs(await M.readRecent("D0FAKEDM123", 12, "haiku")));
  await call("readRecent", { channel: "C0FAKECHAN1", limit: 12, model: "haiku" }, channelReply, async () => msgs(await M.readRecent("C0FAKECHAN1", 12, "haiku")));

  for (const [name, reply] of [
    ["reactions", result('{"reactions":[{"name":"white_check_mark","users":["U0FAKEOWNER"]},{"name":"eyes::skin-tone-2","users":["U0FAKEUSER1","U0FAKEUSER2"]}]}')],
    ["none", result('{"reactions":[]}')],
    ["zod", result('{"reactions":[{"name":5,"users":"U1"},{"name":"x","users":["U1",2]}]}')],
  ] as [string, string][])
    await call("getReactions", { name, channel: "C0FAKECHAN1", ts: "1700000000.000100", model: "haiku" }, reply, async () => await M.getReactions("C0FAKECHAN1", "1700000000.000100", "haiku"));

  // poster.ts (the TS poster seals into the outbox first; the Swift poster is handed a sealed post).
  const text = "넵 확인해볼게요\n\n- 첫째\n  - 들여쓴 줄  \n끝";
  const posts: [string, string, string, string, boolean][] = [
    ["thread reply", "C0FAKECHAN1", "1700000000.000100", result(link("C0FAKECHAN1", "1700000000.000200", "1700000000.000100")), false],
    ["DM top-level", "D0FAKEDM123", "", result(`Sent: ${link("D0FAKEDM123", "1700000000.000300")}`), false],
    ["link is the thread parent", "C0FAKECHAN1", "1700000000.000100", result(link("C0FAKECHAN1", "1700000000.000100")), false],
    ["no link", "C0FAKECHAN1", "1700000000.000100", result("The hook blocked the message."), false],
    ["is_error", "C0FAKECHAN1", "1700000000.000100", JSON.stringify({ type: "result", is_error: true, result: "blocked" }), false],
    ["garbage", "C0FAKECHAN1", "1700000000.000100", "garbage", false],
    ["verify only", "C0FAKECHAN1", "1700000000.000100", result("blocked by hook"), true],
  ];
  for (const [name, channel, threadTs, reply, verifyOnly] of posts)
    await call("postViaMcp", { name, channel, threadTs, text, model: "haiku", verifyOnly }, reply, async () => await P.postViaMcp(channel, threadTs, text, "haiku", verifyOnly));

}
