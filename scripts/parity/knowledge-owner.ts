/**
 * Owner memory vectors (agent D) → knowledge-owner.jsonl, from the real owner.ts in the scratch tree:
 *   voiceSamples   the whole pipeline (tone-only text, filters, dedupe, the seeded shuffle, the cap)
 *   voiceEligible  ownerVoiceEligible against a posted.jsonl world written here
 *   capture        captureOwnerMessages: state/owner.json and knowledge/owner-voice.md
 *   distill        maybeDistill: the prompt, system prompt and model of the run, owner-learned.md, the state
 *   profile        syncOwnerProfile: knowledge/owner-profile/ (files under {home})
 */
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type { Json, ParityContext } from "../export-parity.ts";
import { fixedDate, placeholders, Restore, result, Stubs, textCall, textOrNull, treeJson, withTerms } from "./knowledge-harness.ts";

type Msg = { ts: string; channel: string; text: string; link: string };

export default async (v: ParityContext): Promise<void> => {
  if (v.mode !== "public") return;
  const O = await import("../../src/owner.ts");
  const Po = await import("../../src/posted.ts");
  const { KNOWLEDGE_DIR, loadConfig } = await import("../../src/config.ts");
  const ph = placeholders(v);
  const F = "knowledge-owner";
  const msg = (text: string, channel = "C0FAKECHAN1", ts = "1700000000.000100", link = ""): Msg => ({ ts, channel, text, link });
  const restore = new Restore();
  const stateFile = path.join(v.stateDir, "owner.json");
  const voiceFile = path.join(KNOWLEDGE_DIR, "owner-voice.md");
  const learnedFile = path.join(KNOWLEDGE_DIR, "owner-learned.md");
  const postedFile = path.join(v.stateDir, "posted.jsonl");
  restore.save(stateFile, voiceFile, learnedFile, postedFile, path.join(KNOWLEDGE_DIR, "owner-profile"), path.join(os.homedir(), "parity-profile"));
  const stubs = new Stubs();
  stubs.claude();
  try {
    // ---------------------------------------------------------------- voiceSamples
    const base = [
      msg("넵 회의록은 <https://example.com/notes/7|여기> 보시면 될 것 같아요 <@U0FAKEUSER1>"),
      msg("일단 `service.ts` 0x0000000000000000000000000000000000000001 1.2.3 버전으로 올렸어요"),
      msg("DM 내용은 절대 안 됨", "D0FAKEDM001"),
      msg("zzplaceholderzz 얘기는 여기서"),
      msg("a".repeat(200)),
      msg("ok"),
      msg("네네"),
    ];
    const tricky = [
      msg("확인0x1f 값은 0xABC 이고 0x 단독, 0xZZ 도 있어요"),
      msg("버전 1.2.3, 10:30, 2026-01-02, 3/4 그리고 1,000원 -5 v2"),
      msg("링크 http://x.y/z?q=1 그리고 <https://a.b|label> 그리고 <mailto:a@example.com|메일> 끝"),
      msg("<@U0FAKE1> <#C0FAKE|general> <!here> 확인해요"),
      msg("`a` 와 ``b`` 그리고 `unclosed 코드"),
      msg("토큰 xoxb-FAKE 이거 쓰지 마요"),
      msg("MNEMONIC 문구는 여기 없음"),
      msg("-----begin fake rsa private key 같은 건 안 돼요"),
      msg("확인 1"),
      msg("확인 2"),
      msg("ZZTerm 포함된 문장이에요"),
      msg("ab"),
      msg("x"),
      msg("가".repeat(120)),
      msg("가".repeat(121)),
      msg(`${"😀".repeat(60)}`),
      msg(`${"😀".repeat(61)}`),
      msg("짧은 DM 아님", "D0FAK"),
      msg("그룹 채널", "G0FAKEGRP1"),
      msg("탭\t줄바꿈\n공백 끝﻿"),
      msg("  앞뒤 공백  "),
      msg("Σ 대문자 ΑΣ 끝"),
    ];
    const cases: [Msg[], number, number, string[]][] = [
      [base, 10, 42, ["zzplaceholderzz"]],
      [base, 3, 1, []],
      [tricky, 30, 7, [" zzterm ", "ab"]],
      [tricky, 5, 0, []],
      [tricky, 0, 3, []],
      [tricky, 100, -12345.7, []],
      [tricky, 4, 2147483646, ["확인"]],
      [tricky, 7, 1e15, []],
      [[...tricky, ...base].reverse(), 12, 1765800000000, []],
      [[], 10, 5, []],
    ];
    for (const [voice, n, seed, terms] of cases) v.add(F, "voiceSamples", { voice, n, seed, terms }, O.voiceSamples(voice, n, seed, terms));

    // ---------------------------------------------------------------- ownerVoiceEligible (posted.jsonl world)
    const OWNER = "U0FAKEOWNER";
    const world: Json[] = [
      { at: v.now - 60_000, channel: "C0FAKECHAN1", ts: "1768446185.000100", fp: Po.fingerprint("오늘 배포는 오후 세시에 진행합니다 확인 부탁드려요") },
      { at: v.now - 3 * 60_000, channel: "C0FAKECHAN2", fp: Po.fingerprint("넵 확인해볼게요") },
    ];
    fs.writeFileSync(postedFile, `${world.map((e) => JSON.stringify(e)).join("\n")}\n`);
    v.add(F, "postedWorld", null, world);
    type E = { user: string; channel: string; text: string; ts?: string };
    const queries: [E, string][] = [
      [{ user: OWNER, channel: "C0FAKECHAN1", text: "회의는 목요일 오후가 좋을 것 같아요" }, OWNER],
      [{ user: OWNER, channel: "C0FAKECHAN1", text: "오늘 배포는 오후 세시에 진행합니다. 확인 부탁드려요!", ts: "1768446200.000100" }, OWNER],
      [{ user: OWNER, channel: "C0FAKECHAN1", text: "다른 글", ts: "1768446185.000100" }, OWNER],
      [{ user: OWNER, channel: "C0FAKECHAN2", text: "넵 확인해볼게요" }, OWNER],
      [{ user: OWNER, channel: "C0FAKECHAN2", text: "넵 확인해볼게요", ts: "1767000000.000100" }, OWNER],
      [{ user: OWNER, channel: "D0FAKEDM001", text: "DM 내용" }, OWNER],
      [{ user: OWNER, channel: "C0FAKECHAN1", text: ":robot_face: **결론**" }, OWNER],
      [{ user: OWNER, channel: "C0FAKECHAN1", text: `<@${OWNER}|Alex> 이거 해줘` }, OWNER],
      [{ user: OWNER, channel: "C0FAKECHAN1", text: `<@${OWNER}> 이거 해줘` }, OWNER],
      [{ user: OWNER, channel: "C0FAKECHAN1", text: "<@U0FAKECOLL2> 확인 부탁해요" }, OWNER],
      [{ user: "U0FAKECOLL2", channel: "C0FAKECHAN1", text: "x" }, OWNER],
      [{ user: "", channel: "C0FAKECHAN1", text: "주인 없음" }, ""],
    ];
    for (const [m, owner] of queries) v.add(F, "voiceEligible", { message: m, owner }, O.ownerVoiceEligible(m, owner));
    fs.rmSync(postedFile, { force: true });

    // ---------------------------------------------------------------- captureOwnerMessages
    const many = Array.from({ length: 150 }, (_, i) => msg(`예전 메시지 ${i}`, "C0FAKECHAN1", `${1700000000 + i}.000100`, `https://x/p${i}`));
    const captures: [Json | null, Msg[], string[]][] = [
      [
        null,
        [
          msg("두 번째로 온 메시지", "C0FAKECHAN1", "1700000300.000100", "https://x/p2"),
          msg("먼저 온 메시지\n여러 줄   공백", "C0FAKECHAN2", "1700000100.000100", "https://x/p1"),
          msg("zzsecretproject 얘기", "C0FAKECHAN1", "1700000400.000100", "https://x/p3"),
          msg("ghp_FAKEaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa 토큰", "C0FAKECHAN1", "1700000500.000100", "https://x/p4"),
          msg("x", "C0FAKECHAN1", "1700000600.000100", "https://x/p5"),
          msg("   ", "C0FAKECHAN1", "1700000700.000100", "https://x/p6"),
          msg(`긴 글 ${"가".repeat(500)}`, "C0FAKECHAN1", "1700000800.000100", "https://x/p7"),
        ],
        ["zzsecretproject"],
      ],
      [
        { voice: many, pending: many.slice(-190), lastDistillAt: 5 },
        [
          msg("예전 메시지 149 다시", "C0FAKECHAN1", "1700000149.000100", "https://x/dup"),
          msg("새 메시지 A", "C0FAKECHAN2", "1700000149.000100", "https://x/a"),
          msg("새 메시지 B", "C0FAKECHAN1", "1600000000.000100", "https://x/b"),
          msg("새 메시지 C", "C0FAKECHAN1", "1800000000.000100", "https://x/c"),
          msg("새 메시지 C 중복", "C0FAKECHAN1", "1800000000.000100", "https://x/c2"),
        ],
        [],
      ],
      [{ voice: [msg("기존", "C0FAKECHAN1", "1700000000.000100", "https://x/0")], pending: [], lastDistillAt: 0 }, [msg("모두 걸러짐 xoxp-FAKE")], []],
      [null, [msg("시각이 이상한 메시지", "C0FAKECHAN1", "abc.def", "https://x/bad")], []],
    ];
    for (const [before, msgs, terms] of captures) {
      fs.rmSync(stateFile, { force: true });
      fs.rmSync(voiceFile, { force: true });
      if (before) fs.writeFileSync(stateFile, JSON.stringify(before, null, 2));
      await withTerms(terms, async () => {
        try {
          O.captureOwnerMessages(msgs);
        } catch {
          /* an unusable ts: the state is already written, the voice file is not (Swift logs instead) */
        }
      });
      v.add(F, "capture", { before, msgs, terms }, { state: textOrNull(stateFile), voice: textOrNull(voiceFile) });
    }

    // ---------------------------------------------------------------- maybeDistill
    const cfg = loadConfig();
    const pend = (n: number, extra = "") => Array.from({ length: n }, (_, i) => msg(`입장 ${i}${extra}`, "C0FAKECHAN1", `${1767000000 + i * 60}.000100`, `https://x/d${i}`));
    const distills: [Json, string | null, string, string[]][] = [
      [{ voice: [], pending: [], lastDistillAt: 0 }, null, "## 최근 입장·결정\n- x", []],
      [{ voice: [], pending: pend(3), lastDistillAt: v.now - 3600_000 }, null, "## 최근 입장·결정\n- x", []],
      [{ voice: [], pending: pend(3, "\n  여러   줄"), lastDistillAt: v.now - 13 * 3600_000 }, null, "  ## 최근 입장·결정\n- (2026-01-15) 배포는 목요일로 — 테스트 시간 (https://x/d0)\n\n## 진행 중·미정\n- 없음  ", []],
      [{ voice: [], pending: pend(10, ` ${"나".repeat(700)}`), lastDistillAt: v.now }, "# 이전 기억\n\n## 최근 입장·결정\n- 예전 것\n", "## 최근 입장·결정\n- 새 것", []],
      [{ voice: [], pending: pend(12), lastDistillAt: 0, extra: "kept" }, null, "형식이 안 맞는 답", []],
      [{ voice: [], pending: pend(12), lastDistillAt: 0 }, "기존", "## 최근 입장·결정\n- ZZhidden 프로젝트", ["zzhidden"]],
    ];
    for (const [state, learned, reply, terms] of distills) {
      fs.writeFileSync(stateFile, JSON.stringify(state, null, 2));
      fs.rmSync(learnedFile, { force: true });
      if (learned !== null) fs.writeFileSync(learnedFile, learned);
      stubs.replies("claude", [result(reply)]);
      await withTerms(terms, () => stubs.use(() => fixedDate(() => O.maybeDistill(cfg))));
      const calls = stubs.take("claude").map(textCall);
      v.add(F, "distill", { state, learned, reply, terms }, { calls, learned: textOrNull(learnedFile), state: textOrNull(stateFile) });
    }

    // ---------------------------------------------------------------- syncOwnerProfile ({home} files)
    const profileHome = path.join(os.homedir(), "parity-profile");
    const out = path.join(KNOWLEDGE_DIR, "owner-profile");
    type P = { files: Record<string, string>; dirs: string[]; before: Record<string, string>; beforeDirs: string[]; entries: string[] | null };
    const profiles: P[] = [
      {
        files: { "me.md": "나는 백엔드 엔지니어다\n", "style.md": "짧게 답한다" },
        dirs: ["sub.md"],
        before: { "stale.md": "old", "notes.txt": "x" },
        beforeDirs: [],
        entries: ["~/parity-profile/me.md", "~/parity-profile/missing.md", "~/parity-profile/sub.md", "/nonexistent-FAKE/abs.md", "~/parity-profile/style.md"],
      },
      { files: {}, dirs: [], before: { "me.md": "x" }, beforeDirs: [], entries: null },
      { files: { "me.md": "a" }, dirs: [], before: {}, beforeDirs: ["leftover"], entries: ["~/parity-profile/me.md"] },
    ];
    for (const p of profiles) {
      fs.rmSync(profileHome, { recursive: true, force: true });
      fs.rmSync(out, { recursive: true, force: true });
      fs.mkdirSync(profileHome, { recursive: true });
      for (const [k, t] of Object.entries(p.files)) fs.writeFileSync(path.join(profileHome, k), t);
      for (const d of p.dirs) fs.mkdirSync(path.join(profileHome, d));
      fs.mkdirSync(out, { recursive: true });
      for (const [k, t] of Object.entries(p.before)) fs.writeFileSync(path.join(out, k), t);
      for (const d of p.beforeDirs) fs.mkdirSync(path.join(out, d));
      const c = { ...cfg, knowledge: { ...cfg.knowledge, ...(p.entries ? { ownerProfileFiles: p.entries } : { ownerProfileFiles: undefined }) } };
      const r = v.attempt(() => {
        O.syncOwnerProfile(c);
        return null;
      });
      v.add(F, "profile", p as unknown as Json, ph.strip({ result: r, files: treeJson(out) }));
    }
  } finally {
    stubs.remove();
    restore.restore();
  }
};
