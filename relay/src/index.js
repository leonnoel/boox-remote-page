// A tiny ntfy-compatible message relay for the Remote page KOReader plugin.
//
// Supports the subset of the ntfy.sh API the plugin and a chat assistant use:
//   GET|POST|PUT /<topic>/publish?message=...   (aliases: /send, /trigger)
//   GET          /<topic>/json?poll=1&since=<unix time|message id|all>
// Each topic is a Durable Object holding its recent messages in SQLite, so a
// message is readable everywhere the moment it's published. The topic name
// is the only secret: anyone who knows it can publish and read.

import { DurableObject } from "cloudflare:workers";

const TOPIC_PATTERN = /^[A-Za-z0-9_-]{1,64}$/;
const MAX_MESSAGE_BYTES = 4096;
const MESSAGE_TTL_SECONDS = 12 * 60 * 60;
const MAX_STORED_MESSAGES = 100;

export class Topic extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
    this.sql.exec(
      "CREATE TABLE IF NOT EXISTS messages (id TEXT PRIMARY KEY, time INTEGER NOT NULL, message TEXT NOT NULL)",
    );
  }

  publish(topic, message) {
    const now = Math.floor(Date.now() / 1000);
    const id = crypto.randomUUID().replaceAll("-", "").slice(0, 12);
    this.sql.exec("INSERT INTO messages (id, time, message) VALUES (?, ?, ?)", id, now, message);
    this.sql.exec("DELETE FROM messages WHERE time < ?", now - MESSAGE_TTL_SECONDS);
    this.sql.exec(
      "DELETE FROM messages WHERE id NOT IN (SELECT id FROM messages ORDER BY time DESC LIMIT ?)",
      MAX_STORED_MESSAGES,
    );
    return toEvent(topic, { id, time: now, message });
  }

  poll(topic, since) {
    let rows;
    if (since === "all" || since === "") {
      rows = this.sql.exec("SELECT id, time, message FROM messages ORDER BY time, rowid").toArray();
    } else if (/^\d+$/.test(since)) {
      rows = this.sql
        .exec("SELECT id, time, message FROM messages WHERE time >= ? ORDER BY time, rowid", Number(since))
        .toArray();
    } else {
      // A message id: everything published after it.
      rows = this.sql
        .exec(
          "SELECT id, time, message FROM messages WHERE rowid > (SELECT rowid FROM messages WHERE id = ?) ORDER BY time, rowid",
          since,
        )
        .toArray();
    }
    return rows.map((row) => toEvent(topic, row));
  }
}

function toEvent(topic, { id, time, message }) {
  return {
    id,
    time,
    expires: time + MESSAGE_TTL_SECONDS,
    event: "message",
    topic,
    message,
  };
}

function json(body, status = 200) {
  return new Response(JSON.stringify(body) + "\n", {
    status,
    headers: { "Content-Type": "application/json", "Access-Control-Allow-Origin": "*" },
  });
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const [topic, action, ...rest] = url.pathname.split("/").filter(Boolean);
    if (!topic || !TOPIC_PATTERN.test(topic) || rest.length > 0) {
      return json({ error: "not found" }, 404);
    }
    const stub = env.TOPIC.get(env.TOPIC.idFromName(topic));

    if (["publish", "send", "trigger"].includes(action)) {
      let message = url.searchParams.get("message") ?? url.searchParams.get("m") ?? "";
      if (!message && (request.method === "POST" || request.method === "PUT")) {
        message = await request.text();
      }
      message = message.trim() || "triggered";
      if (new TextEncoder().encode(message).length > MAX_MESSAGE_BYTES) {
        return json({ error: "message too long" }, 413);
      }
      return json(await stub.publish(topic, message));
    }

    if (action === "json" && request.method === "GET") {
      const events = await stub.poll(topic, url.searchParams.get("since") ?? "all");
      return new Response(events.map((e) => JSON.stringify(e) + "\n").join(""), {
        headers: { "Content-Type": "application/x-ndjson" },
      });
    }

    return json({ error: "not found" }, 404);
  },
};
