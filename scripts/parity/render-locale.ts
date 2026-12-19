/**
 * Agent A (renderers): String.prototype.localeCompare as the tour sort uses it (review-tour.ts buildTour: findings of
 * one severity ordered by path). Pairwise over a corpus of path-like strings: punctuation, digits, case, prefixes,
 * accents (NFC and NFD), Hangul, fullwidth, emoji. The input records the collator's resolved locale. Public only.
 */
import type { ParityContext } from "../export-parity.ts";

const CORPUS = [
  "", "a", "A", "b", "B", "z", "Z", "0", "1", "9", "10", "a1", "a2", "a10", "a b", "a-b", "a_b", "a.b", "a/b", "a~b", "a#b", "a@b",
  "ab", "aB", "Ab", "_x", "-x", ".x", "~x", "src/a.ts", "src/A.ts", "src/a-b.ts", "src/a_b.ts", "src/a/b.ts", "src/ab.ts", "src/app.ts",
  "src/app/old.ts", "src/app/service.ts", "src/apps/x.ts", "Src/a.ts", "README.md", "readme.md", "café.ts", "café.ts", "cafe.ts",
  "caff.ts", "ä.ts", "ä.ts", "가.ts", "나.ts", "한.ts", "한글/파일.ts", "ｆｕｌｌ.ts", "😀.ts", "a\tb", "Ω.ts", "ж.ts",
];

/** A bot started with LANG=ko_KR.UTF-8 collates with the Korean tailoring (V8 takes ICU's default locale from env). */
const KO = ["", "a", "A", "z", "0", "_x", "가.ts", "나.ts", "한.ts", "한글/파일.ts", "漢.ts", "ä.ts", "src/a.ts", "src/한.ts", "src/漢.ts", "😀.ts"];

export default async (v: ParityContext) => {
  if (v.mode !== "public") return;
  const locale = new Intl.Collator().resolvedOptions().locale;
  for (let i = 0; i < CORPUS.length; i++)
    for (let j = i + 1; j < CORPUS.length; j++) {
      const a = CORPUS[i];
      const b = CORPUS[j];
      v.add("render-locale", "localeCompare", { a, b, locale }, [a.localeCompare(b), b.localeCompare(a)]);
    }
  const ko = new Intl.Collator("ko").resolvedOptions().locale;
  for (let i = 0; i < KO.length; i++)
    for (let j = i + 1; j < KO.length; j++) v.add("render-locale", "localeCompare", { a: KO[i], b: KO[j], locale: ko }, [KO[i].localeCompare(KO[j], "ko"), KO[j].localeCompare(KO[i], "ko")]);
};
