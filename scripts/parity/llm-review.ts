/**
 * Agent A (SlackMeLLM): the review STAGE argv (review.ts agyArgs, codeReviewArgs, verifyArgs; SEAMS L3), normalised per
 * the argv convention (the stage-B hook command → "<hook:review-bash>", data dirs → <state>/<data>/<code>). The input
 * carries what the Swift ReviewStageRequest carries: the prompt, the model, the timeout, the extra dir, the system.
 * Public only.
 */
import type { ParityContext } from "../export-parity.ts";

export default async (v: ParityContext) => {
  if (v.mode !== "public") return;
  const { agyArgs, codeReviewArgs, verifyArgs, VERIFY_SYSTEM } = await import("../../src/review.ts");
  const { loadConfig } = await import("../../src/config.ts");
  const base = loadConfig();
  const withReview = (r: Partial<typeof base.review>) => ({ ...base, review: { ...base.review, ...r } });
  const materialize = (s: string) => s.split("{state}").join(v.stateDir).split("{data}").join(v.dataRoot).split("{code}").join(v.codeRoot);

  const stageA = [
    "You are an adversarial code reviewer. Files in the current directory:\n- pr.json: the pull request's metadata\nDo not run anything.",
    "-starts with a dash",
    "한국어 프롬프트 \"quoted\" 'single' $HOME `tick`",
  ];
  const agy: [string, number, string | null][] = [
    ["gemini-3-pro-preview", 30, null],
    ["gemini-3-flash", 1, "{data}/review/jobs/7/pr"],
    [base.review.agyModel, base.review.timeoutMin, "{state}/x y/'q'"],
  ];
  for (const [model, timeoutMin, addDir] of agy)
    for (const prompt of stageA) {
      const real = addDir === null ? undefined : materialize(addDir);
      v.add("llm-review", "agyArgs", { prompt, model, timeoutSec: timeoutMin * 60, addDir }, v.normalizeArgv(agyArgs(withReview({ agyModel: model, timeoutMin }) as never, prompt, real)));
    }

  for (const model of ["opus", "claude-opus-4-1", base.review.claudeModel])
    for (const prompt of ["/code-review high review/pr-7-a1b2c3d4", "/code-review xhigh feature/한국어-브랜치", "-p"])
      v.add("llm-review", "codeReviewArgs", { prompt, model }, v.normalizeArgv(codeReviewArgs(withReview({ claudeModel: model }) as never, prompt)));

  for (const model of ["opus", "sonnet", base.review.claudeModel])
    v.add("llm-review", "verifyArgs", { model, system: VERIFY_SYSTEM }, v.normalizeArgv(verifyArgs(withReview({ claudeModel: model }) as never)));
};
