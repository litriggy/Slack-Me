import { execFile } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { promisify } from "node:util";
import { REPOS_DIR, type RepoSpec } from "./config.ts";
import { JsonStore, log } from "./state.ts";

const run = promisify(execFile);

export interface RepoHead {
  name: string;
  slug: string;
  branch: string;
  sha: string;
  date: string;
}

const fetchedAt = new JsonStore<Record<string, number>>("repo-fetch.json", () => ({}));
let inflight: Promise<RepoHead[]> | null = null;

async function git(cwd: string, ...args: string[]): Promise<string> {
  const { stdout } = await run("git", args, { cwd, timeout: 180_000, maxBuffer: 16 << 20 });
  return stdout.trim();
}

/**
 * Keeps a dedicated, read-only clone per repo at origin/<branch>.
 * These clones are owned by the bot, so a hard reset to origin is safe here.
 */
async function syncOne(spec: RepoSpec, maxAgeSec: number, force: boolean): Promise<RepoHead> {
  const dir = path.join(REPOS_DIR, spec.name);
  fs.mkdirSync(REPOS_DIR, { recursive: true });
  const last = fetchedAt.read()[spec.name] ?? 0;
  const stale = force || Date.now() - last > maxAgeSec * 1000;

  if (!fs.existsSync(path.join(dir, ".git"))) {
    log("repos", `clone ${spec.slug}`);
    await run("gh", ["repo", "clone", spec.slug, dir, "--", "--branch", spec.branch, "--single-branch"], {
      timeout: 600_000,
    });
    fetchedAt.update((m) => void (m[spec.name] = Date.now()));
  } else if (stale) {
    try {
      await git(dir, "fetch", "--quiet", "--prune", "origin", spec.branch);
      await git(dir, "checkout", "--quiet", "-B", spec.branch, `origin/${spec.branch}`);
      await git(dir, "reset", "--quiet", "--hard", `origin/${spec.branch}`);
      await git(dir, "clean", "-fdq");
      fetchedAt.update((m) => void (m[spec.name] = Date.now()));
    } catch (e) {
      // Answer from the last good checkout rather than failing the question.
      log("repos", `fetch failed for ${spec.slug}, using cached checkout:`, (e as Error).message);
    }
  }
  const [sha, date] = (await git(dir, "log", "-1", "--format=%h%x09%cs")).split("\t");
  return { name: spec.name, slug: spec.slug, branch: spec.branch, sha, date };
}

export function syncRepos(specs: RepoSpec[], maxAgeSec: number, force = false): Promise<RepoHead[]> {
  // Coalesce concurrent callers so two questions don't fetch the same repo at once.
  if (!inflight) {
    inflight = Promise.all(specs.map((s) => syncOne(s, maxAgeSec, force))).finally(() => {
      inflight = null;
    });
  }
  return inflight;
}
