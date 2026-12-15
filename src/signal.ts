import { randomBytes } from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { STATE_DIR } from "./config.ts";
import { log } from "./state.ts";

/**
 * Loopback-only receiver for the notification watcher (the macOS app): it tells us "a Slack notification just
 * arrived" so the poll loop can check right away instead of waiting out its backoff interval.
 * The watcher never sends content, just a poke, so this trusts it only enough to wake the loop —
 * the next tick still goes through the normal channel allowlist, scope gate and output gate.
 */
const AUTH_PATH = path.join(STATE_DIR, "signal-auth.json");

/** Validates the watcher's body: ids and timestamps only (Slack logs the text as [REDACTED]). */
export function parseSignal(body: string): SignalRef {
  let o: Record<string, unknown> = {};
  try {
    o = JSON.parse(body || "{}");
  } catch {
    return {};
  }
  const pick = (k: string, re: RegExp) => (typeof o[k] === "string" && re.test(o[k] as string) ? (o[k] as string) : undefined);
  const TS = /^\d{9,11}\.\d{1,6}$/;
  return {
    channel: pick("channel", /^[CDG][A-Z0-9]{6,}$/),
    ts: pick("ts", TS),
    threadTs: pick("thread_ts", TS),
    user: pick("user", /^[UW][A-Z0-9]{6,}$/),
  };
}

export interface SignalRef {
  channel?: string;
  ts?: string; // the notified message
  threadTs?: string;
  user?: string;
}

export function startSignalServer(onSignal: (ref: SignalRef) => void): Promise<{ port: number; stop(): void }> {
  const token = randomBytes(24).toString("hex");
  const server = http.createServer((req, res) => {
    if (req.method !== "POST" || req.url !== "/signal" || req.socket.remoteAddress?.replace("::ffff:", "") !== "127.0.0.1") {
      res.writeHead(404).end();
      return;
    }
    if (req.headers["x-signal-token"] !== token) {
      res.writeHead(403).end();
      return;
    }
    let body = "";
    req.on("data", (c) => {
      if (body.length < 1024) body += c;
    });
    req.on("end", () => {
      res.writeHead(204).end();
      onSignal(parseSignal(body));
    });
  });
  return new Promise((resolve) => {
    server.listen(0, "127.0.0.1", () => {
      const port = (server.address() as { port: number }).port;
      fs.mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 });
      fs.writeFileSync(AUTH_PATH, JSON.stringify({ port, token }), { mode: 0o600 });
      log("signal", `알림 감시 앱의 신호 수신 대기 중 (127.0.0.1:${port})`);
      resolve({
        port,
        stop: () => {
          server.close();
          fs.rmSync(AUTH_PATH, { force: true });
        },
      });
    });
  });
}
