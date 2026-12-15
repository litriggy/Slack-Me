/**
 * Copies what the shared app needs from node_modules into <bot>/node_modules: the production dependency closure plus
 * tsx (it runs the TypeScript) and its own dependencies. Offline — it copies this repo's installed packages, exactly the
 * versions package-lock.json pinned. Left out: fsevents (watch mode only, a native addon), source maps, nested
 * node_modules that npm did not count as part of the closure.
 *
 *   node --import tsx release/node-modules.ts <bot dir>
 */
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

const bot = path.resolve(process.argv[2] ?? "");
if (!process.argv[2]) {
  console.error("usage: node-modules <bot dir>");
  process.exit(2);
}
const query = (q: string) => JSON.parse(execFileSync("npm", ["query", q], { encoding: "utf8", maxBuffer: 64 << 20 })) as { location?: string; name?: string }[];
const locations = new Set(
  [...query(".prod"), ...query("#tsx, #tsx *")]
    .map((p) => p.location ?? "")
    .filter((l) => l.startsWith("node_modules/") && !/(^|\/)fsevents$/.test(l)),
);

let files = 0;
let bytes = 0;
function copyDir(from: string, to: string): void {
  fs.mkdirSync(to, { recursive: true });
  for (const e of fs.readdirSync(from, { withFileTypes: true })) {
    if (e.name === "node_modules") continue; // nested packages are their own locations
    const a = path.join(from, e.name);
    const b = path.join(to, e.name);
    if (e.isSymbolicLink()) continue; // .bin links and the like: nothing at runtime needs them
    if (e.isDirectory()) copyDir(a, b);
    else if (!e.name.endsWith(".map")) {
      fs.copyFileSync(a, b);
      fs.chmodSync(b, fs.statSync(a).mode & 0o755);
      files++;
      bytes += fs.statSync(a).size;
    }
  }
}
for (const loc of [...locations].sort()) copyDir(path.resolve(loc), path.join(bot, loc));
console.log(`node_modules: ${locations.size} packages · ${files} files · ${(bytes / 1048576).toFixed(1)} MB`);
