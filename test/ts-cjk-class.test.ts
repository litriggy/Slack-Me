// The "no stray Chinese characters" class in review-guard.ts cleanFlow and site-publish.ts goodFlow (wave 2 trap fix).
// It covers U+3400–U+9FFF and the CJK compatibility ideographs U+F900–U+FAFF. A raw U+F900 in the source is NFC-normalised
// to U+8C48 by some tools; the range then starts at U+8C48 and swallows every Hangul syllable (U+AC00–U+D7A3), so every
// Korean diagram is dropped. The sources now hold the class as ASCII escapes. Everything below is built from code points
// (and the backslash from its char code), so no tool can turn it back into raw characters.
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";

process.env.SLACKME_TEST_STATE_DIR ??= fs.mkdtempSync(path.join(os.tmpdir(), "acs-cjk-"));
const { cleanFlow } = await import("../src/review-guard.ts");
const { goodFlow } = await import("../src/site-publish.ts");

const ch = (cp: number) => String.fromCodePoint(cp);
const B = String.fromCharCode(92);
const HANGUL = ["서버가 응답", "캐시 만료", ch(0xac00), ch(0xd7a3), ch(0x3131)]; // 가, 힣, the jamo ㄱ
const CHINESE = [ch(0xf900), ch(0xfa0e), ch(0xfaff), ch(0x8c48), ch(0x4e00), ch(0x3400), ch(0x9fff)];

test("Hangul does not match the class; U+F900 (and the rest of both ranges) does", () => {
  assert.equal(goodFlow(HANGUL), true);
  assert.deepEqual(cleanFlow(HANGUL.slice(0, 5)), HANGUL.slice(0, 5));
  for (const c of CHINESE) {
    const label = `U+${c.codePointAt(0)!.toString(16).toUpperCase()}`;
    assert.equal(goodFlow(["서버가 응답", `캐시 ${c} 만료`]), false, label);
    assert.equal(cleanFlow(["서버가 응답", `캐시 ${c} 만료`]), undefined, label);
  }
  assert.equal(goodFlow(["a", ch(0xf8ff)]), true, "just below the compatibility block");
  assert.equal(goodFlow(["a", ch(0xfb00)]), true, "just above it");
});

test("the sources hold the class as ASCII escapes, with no raw compatibility ideograph", () => {
  const escaped = `[${B}u3400-${B}u9fff${B}uf900-${B}ufaff]`;
  for (const f of ["review-guard.ts", "site-publish.ts"]) {
    const src = fs.readFileSync(path.join(import.meta.dirname, "..", "src", f), "utf8");
    assert.ok(src.includes(`/${escaped}/.test(`), f);
    const raw = [...src].filter((c) => c.codePointAt(0)! >= 0xf900 && c.codePointAt(0)! <= 0xfaff);
    assert.deepEqual(raw, [], `${f}: raw U+F900–U+FAFF`);
  }
});

test("why: the same class written raw and NFC-normalised matches Hangul", () => {
  const raw = `[${ch(0x3400)}-${ch(0x9fff)}${ch(0xf900)}-${ch(0xfaff)}]`;
  assert.equal(new RegExp(raw).test("한"), false);
  assert.equal(new RegExp(raw.normalize("NFC")).test("한"), true, "U+F900 → U+8C48 widens the range over Hangul");
});
