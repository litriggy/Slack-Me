/**
 * The team preset the shared app's setup screen prefills: the code repos this install answers from — team-level
 * (org GitHub URLs), never anything personal. Printed as JSON for templates/team-preset.json in the staged app.
 */
import { loadConfig } from "../src/config.ts";

const repos = loadConfig().repos.map((r) => `https://github.com/${r.slug}`);
process.stdout.write(`${JSON.stringify({ repos }, null, 2)}\n`);
