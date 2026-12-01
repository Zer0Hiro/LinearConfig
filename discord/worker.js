// Cloudflare Worker with two entrances (all secrets set by discord/setup.sh):
//   POST /        Linear webhook -> #linear (issue created, status changed, comment added).
//                 Secrets: LINEAR_WEBHOOK_SECRET, DISCORD_WEBHOOK_URL (#linear).
//   POST /github  GitHub webhook -> #github, @mentioning whoever has to act (requested reviewers, PR author,
//                 people @mentioned in comments). Secrets: GITHUB_WEBHOOK_SECRET, DISCORD_GITHUB_WEBHOOK_URL,
//                 DISCORD_USERS = JSON {"github-login": "discord-user-id"}.
const MAX_AGE_MS = 60_000; // reject replays of old deliveries
const enc = new TextEncoder();

async function validSignature(secret, body, signature) {
  if (!secret || !signature) return false;
  const key = await crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const mac = new Uint8Array(await crypto.subtle.sign("HMAC", key, enc.encode(body)));
  const expected = enc.encode([...mac].map((b) => b.toString(16).padStart(2, "0")).join(""));
  const given = enc.encode(signature);
  return expected.byteLength === given.byteLength && crypto.subtle.timingSafeEqual(expected, given);
}

const color = (hex) => (hex ? parseInt(hex.replace("#", ""), 16) : 0x5e6ad2);

// Returns a Discord embed for the events we care about, or null to ignore the event.
function toEmbed(p) {
  const d = p.data ?? {};
  const who = p.actor?.name ?? "Someone";

  if (p.type === "Issue") {
    let what;
    if (p.action === "create") what = "created this issue";
    else if (p.action === "update" && p.updatedFrom && "stateId" in p.updatedFrom) what = `moved it to **${d.state?.name ?? "?"}**`;
    else return null;
    const fields = [
      { name: "Status", value: d.state?.name ?? "-", inline: true },
      { name: "Assignee", value: d.assignee?.name ?? "Unassigned", inline: true },
    ];
    if (d.labels?.length) fields.push({ name: "Labels", value: d.labels.map((l) => l.name).join(", "), inline: true });
    return {
      title: `${d.identifier} ${d.title}`.slice(0, 256),
      url: p.url,
      description: `${who} ${what}`,
      color: color(d.state?.color),
      fields,
      timestamp: d.updatedAt,
    };
  }

  if (p.type === "Comment" && p.action === "create") {
    const issue = d.issue ?? {};
    return {
      title: `Comment on ${issue.identifier ?? ""} ${issue.title ?? ""}`.trim().slice(0, 256),
      url: p.url,
      description: `**${who}:** ${d.body ?? ""}`.slice(0, 4000),
      color: color(),
      timestamp: d.createdAt,
    };
  }

  return null;
}

// ---------- GitHub -> #github with mentions ----------

// Who must act, per event. Returns {logins, text, title, url} or null to ignore.
function githubAction(event, p) {
  const pr = p.pull_request ?? p.issue;
  if (!pr) return null;
  const ref = `PR #${pr.number}`;
  const author = pr.user?.login;
  const actor = p.sender?.login;
  const notActor = (logins) => [...new Set(logins.filter((l) => l && l.toLowerCase() !== actor?.toLowerCase()))];
  const mentioned = (text) => [...(text ?? "").matchAll(/(?<![\w`])@([A-Za-z0-9](?:[A-Za-z0-9-]{0,38}))/g)].map((m) => m[1]);

  if (event === "pull_request" && p.action === "review_requested" && p.requested_reviewer) {
    return { logins: notActor([p.requested_reviewer.login]), text: `please review ${ref}`, title: pr.title, url: pr.html_url };
  }
  if (event === "pull_request_review" && p.action === "submitted") {
    const verdict = { approved: "approved", changes_requested: "requested changes on", commented: "reviewed" }[p.review?.state] ?? "reviewed";
    const what = p.review?.state === "approved" ? `${actor} ${verdict} ${ref} - ready to merge` : `${actor} ${verdict} ${ref}`;
    return { logins: notActor([author, ...mentioned(p.review?.body)]), text: what, title: pr.title, url: p.review?.html_url ?? pr.html_url, quote: p.review?.body };
  }
  if (event === "issue_comment" && p.action === "created" && p.issue?.pull_request) {
    return { logins: notActor([author, ...mentioned(p.comment?.body)]), text: `${actor} commented on ${ref}`, title: pr.title, url: p.comment?.html_url ?? pr.html_url, quote: p.comment?.body };
  }
  return null;
}

async function handleGithub(request, env) {
  const body = await request.text();
  const sig = request.headers.get("x-hub-signature-256") ?? "";
  if (!sig.startsWith("sha256=") || !(await validSignature(env.GITHUB_WEBHOOK_SECRET, body, sig.slice(7)))) {
    return new Response("Invalid signature", { status: 401 });
  }
  const event = request.headers.get("x-github-event");
  if (event === "ping") return new Response("pong");
  let payload;
  try {
    payload = JSON.parse(body);
  } catch {
    return new Response("Bad JSON", { status: 400 });
  }
  const action = githubAction(event, payload);
  if (!action || !action.logins.length) return new Response("Ignored");

  let users = {};
  try {
    users = Object.fromEntries(Object.entries(JSON.parse(env.DISCORD_USERS || "{}")).map(([k, v]) => [k.toLowerCase(), String(v)]));
  } catch {}
  const ids = [];
  const who = action.logins.map((l) => {
    const id = users[l.toLowerCase()];
    if (id && /^\d+$/.test(id)) { ids.push(id); return `<@${id}>`; }
    return `**@${l}**`; // not in DISCORD_USERS: show the name, no ping
  });
  const quote = action.quote ? action.quote.trim().slice(0, 300) : "";
  const res = await fetch(env.DISCORD_GITHUB_WEBHOOK_URL, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      username: "GitHub",
      content: `${who.join(" ")} ${action.text}`.slice(0, 1900),
      embeds: [{ title: action.title.slice(0, 256), url: action.url, description: quote || undefined, color: 0x24292f }],
      allowed_mentions: { parse: [], users: ids }, // ping exactly these people, never @everyone
    }),
  });
  return res.ok ? new Response("OK") : new Response(`Discord returned ${res.status}`, { status: 502 });
}

export default {
  async fetch(request, env) {
    if (request.method !== "POST") return new Response("Method not allowed", { status: 405 });
    if (new URL(request.url).pathname === "/github") return handleGithub(request, env);

    const body = await request.text();
    if (!(await validSignature(env.LINEAR_WEBHOOK_SECRET, body, request.headers.get("linear-signature")))) {
      return new Response("Invalid signature", { status: 401 });
    }
    let payload;
    try {
      payload = JSON.parse(body);
    } catch {
      return new Response("Bad JSON", { status: 400 });
    }
    if (!(Math.abs(Date.now() - payload.webhookTimestamp) <= MAX_AGE_MS)) {
      return new Response("Stale webhook", { status: 401 });
    }

    const embed = toEmbed(payload);
    if (!embed) return new Response("Ignored");

    const res = await fetch(env.DISCORD_WEBHOOK_URL, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      // allowed_mentions: a comment containing @everyone must not ping the server
      body: JSON.stringify({ username: "Linear", embeds: [embed], allowed_mentions: { parse: [] } }),
    });
    return res.ok ? new Response("OK") : new Response(`Discord returned ${res.status}`, { status: 502 });
  },
};
