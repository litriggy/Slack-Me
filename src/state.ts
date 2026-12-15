import fs from "node:fs";
import path from "node:path";
import { STATE_DIR } from "./config.ts";

/** Small JSON file store with atomic writes. */
export class JsonStore<T> {
  private readonly file: string;
  constructor(name: string, private readonly fallback: () => T, dir = STATE_DIR) {
    fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
    this.file = path.join(dir, name);
  }
  read(): T {
    try {
      return JSON.parse(fs.readFileSync(this.file, "utf8")) as T;
    } catch {
      return this.fallback();
    }
  }
  write(value: T): void {
    const tmp = `${this.file}.${process.pid}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(value, null, 2), { mode: 0o600 });
    fs.renameSync(tmp, this.file);
  }
  update(fn: (v: T) => T | void): T {
    const cur = this.read();
    const next = fn(cur) ?? cur;
    this.write(next);
    return next;
  }
}

/** Remembers handled Slack message keys so duplicate deliveries are ignored. */
export class SeenSet {
  private readonly store: JsonStore<string[]>;
  private set: Set<string>;
  constructor(name = "seen.json", private readonly cap = 5000, dir?: string) {
    this.store = new JsonStore<string[]>(name, () => [], dir);
    this.set = new Set(this.store.read());
  }
  /** Returns true if the key was new (and records it). */
  claim(key: string): boolean {
    if (this.set.has(key)) return false;
    this.set.add(key);
    const arr = [...this.set];
    if (arr.length > this.cap) this.set = new Set(arr.slice(arr.length - this.cap));
    this.store.write([...this.set]);
    return true;
  }
}

export function log(scope: string, ...args: unknown[]): void {
  console.log(new Date().toISOString(), `[${scope}]`, ...args);
}
