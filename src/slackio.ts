import type { WebClient } from "@slack/web-api";
import type { ThreadLine } from "./answer.ts";
import { isOwnPost } from "./posted.ts";

export interface SlackMsg {
  ts: string;
  thread_ts?: string;
  user?: string;
  bot_id?: string;
  subtype?: string;
  text?: string;
  reply_count?: number;
  latest_reply?: string;
}

/**
 * Reads go through the user token when present (sees every channel the approver is in, no bot
 * invite needed); writes always go through the bot token.
 */
export class SlackIO {
  private names = new Map<string, string>();
  private teamUrl = "";
  constructor(
    readonly bot: WebClient,
    readonly reader: WebClient,
  ) {}

  async init(): Promise<{ botUserId: string }> {
    const a = await this.bot.auth.test();
    this.teamUrl = String(a.url ?? "");
    return { botUserId: String(a.user_id) };
  }

  permalink(channel: string, ts: string, threadTs?: string): string {
    const base = `${this.teamUrl}archives/${channel}/p${ts.replace(".", "")}`;
    return threadTs && threadTs !== ts ? `${base}?thread_ts=${threadTs}&cid=${channel}` : base;
  }

  async userName(id?: string): Promise<string> {
    if (!id) return "unknown";
    const hit = this.names.get(id);
    if (hit) return hit;
    try {
      const r = await this.bot.users.info({ user: id });
      const n = r.user?.profile?.display_name || r.user?.real_name || r.user?.name || id;
      this.names.set(id, n);
      return n;
    } catch {
      return id;
    }
  }

  /** Replaces <@U…> mentions with @names so the model reads who is addressed. */
  async humanize(text: string): Promise<string> {
    const ids = [...new Set([...text.matchAll(/<@([UW][A-Z0-9]+)>/g)].map((m) => m[1]))];
    let out = text;
    for (const id of ids) out = out.split(`<@${id}>`).join(`@${await this.userName(id)}`);
    return out;
  }

  async thread(channel: string, threadTs: string, limit: number): Promise<ThreadLine[]> {
    const r = await this.reader.conversations.replies({ channel, ts: threadTs, limit: 200 });
    const msgs = ((r.messages ?? []) as SlackMsg[]).slice(-limit);
    const out: ThreadLine[] = [];
    for (const m of msgs) {
      out.push({
        user: m.bot_id ? "bot" : await this.userName(m.user),
        text: await this.humanize(m.text ?? ""),
        ts: m.ts,
        isBot: Boolean(m.bot_id) || isOwnPost({ text: m.text ?? "", ts: m.ts }),
      });
    }
    return out;
  }

  /** Top-level messages newer than `oldest`, plus replies of threads that changed since then. */
  async channelSince(channel: string, oldest: string, maxPages = 10): Promise<SlackMsg[]> {
    const top: SlackMsg[] = [];
    let cursor: string | undefined;
    for (let page = 0; page < maxPages; page++) {
      const r = await this.reader.conversations.history({ channel, oldest, limit: 200, cursor });
      top.push(...((r.messages ?? []) as SlackMsg[]));
      cursor = r.response_metadata?.next_cursor || undefined;
      if (!cursor) break;
    }
    const all: SlackMsg[] = [...top];
    for (const m of top) {
      if (m.reply_count && m.latest_reply && m.latest_reply > oldest) {
        const r = await this.reader.conversations.replies({ channel, ts: m.ts, oldest, limit: 200 });
        for (const x of (r.messages ?? []) as SlackMsg[]) if (x.ts !== m.ts && x.ts > oldest) all.push(x);
      }
    }
    return all.sort((a, b) => (a.ts < b.ts ? -1 : 1));
  }

  async channelName(channel: string): Promise<string> {
    try {
      const r = await this.reader.conversations.info({ channel });
      return r.channel?.name ? `#${r.channel.name}` : channel;
    } catch {
      return channel;
    }
  }
}
