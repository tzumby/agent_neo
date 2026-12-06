// agentd's API (docs/architecture.md §6.4), through tailnet-proxy on the same
// host, which knows who's calling from their Tailscale identity.

export class ApiError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

async function request(method, path, body) {
  const init = { method, headers: { Accept: "application/json" }, credentials: "same-origin" };
  if (typeof Blob !== "undefined" && body instanceof Blob) {
    // A photo: its bytes as they are.
    init.headers["Content-Type"] = body.type || "application/octet-stream";
    init.body = body;
  } else if (body !== undefined) {
    init.headers["Content-Type"] = "application/json";
    init.body = JSON.stringify(body);
  }
  let response;
  try {
    response = await fetch(path, init);
  } catch {
    // Offline, or this device dropped off the tailnet.
    throw new ApiError(0, "Can't reach your desktop. Check your connection and that Tailscale is on.");
  }
  const text = await response.text();
  let data = null;
  try {
    data = text ? JSON.parse(text) : null;
  } catch {
    data = null;
  }
  if (!response.ok) {
    throw new ApiError(response.status, data?.error || text.trim() || `Your desktop answered ${response.status}.`);
  }
  return data;
}

const enc = encodeURIComponent;

/**
 * "?agent=<id>" (or "&…" after other parameters) for an agent the person
 * made (docs/project-agents.md); nothing for the main agent, so an older
 * desktop gets the requests it knows.
 */
export function agentParam(agent, first = true) {
  return agent && agent !== "main" ? `${first ? "?" : "&"}agent=${enc(agent)}` : "";
}

/**
 * A message, with where the person is (for "tomorrow at 8"), and the photos
 * uploaded for it (docs/photos.md), only when there are some.
 */
export function withTime(text, images = []) {
  const timezone = Intl.DateTimeFormat().resolvedOptions().timeZone;
  const message = { text, timezone, utc_offset: -new Date().getTimezoneOffset() * 60 };
  if (images.length) message.images = images;
  return message;
}

export const api = {
  status: () => request("GET", "/api/v1/status"),
  session: () => request("GET", "/session"),
  // One conversation's events (and the global ones) with `session`; without
  // it, everything (a desktop from before conversations has only that).
  page: (before, limit, kinds, session) =>
    request("GET", `/api/v1/events/page?limit=${limit}&kinds=${enc(kinds.join(","))}${before ? `&before=${before}` : ""}${session ? `&session=${enc(session)}` : ""}`),
  // The old endpoints: main's, on any desktop.
  send: (text) => request("POST", "/api/v1/messages", withTime(text)),
  // A photo for a message (agentd 0.31.0): `{id}`.
  upload: (blob) => request("POST", "/api/v1/uploads", blob),
  stop: () => request("POST", "/api/v1/stop", {}),
  // `text`, `plan`: the person's version of the card's text, or of a plan
  // card's steps; each left out (undefined) unless they changed it. `note`:
  // what they added to a plan card in their own words (agentd 0.21.0).
  answer: (id, approved, text, plan, forTask, note) =>
    request("POST", `/api/v1/approvals/${enc(id)}`, { approved, text, plan, for_task: forTask || undefined, note: note || undefined }),
  resolve: (id, done) => request("POST", `/api/v1/actions/${enc(id)}`, { choice: done ? "done" : "skip" }),
  // Conversations (agentd 0.16): 404 on an older desktop.
  // `agent`: whose (agentd 0.29); the main agent's without one.
  sessions: (archived, agent) =>
    request("GET", `/api/v1/sessions${archived ? "?archived=1" : ""}${agentParam(agent, !archived)}`),
  getSession: (id) => request("GET", `/api/v1/sessions/${enc(id)}`),
  createSession: (agent) => request("POST", "/api/v1/sessions", agent && agent !== "main" ? { agent } : {}),
  updateSession: (id, change) => request("PATCH", `/api/v1/sessions/${enc(id)}`, change),
  deleteSession: (id) => request("DELETE", `/api/v1/sessions/${enc(id)}`, {}),
  sendTo: (session, text, images) => request("POST", `/api/v1/sessions/${enc(session)}/messages`, withTime(text, images)),
  unqueue: (session, id) => request("DELETE", `/api/v1/sessions/${enc(session)}/queue/${enc(id)}`, {}),
  stopSession: (session) => request("POST", `/api/v1/sessions/${enc(session)}/stop`, {}),
  usage: (days = 30) => request("GET", `/api/v1/usage?days=${days}`),
  settings: () => request("GET", "/api/v1/settings"),
  updateSettings: (settings) => request("PUT", "/api/v1/settings", settings),
  setAutoApprove: (enabled, version) => version === undefined && !enabled
    ? request("PUT", "/api/v1/settings", { auto_approve: false })
    : request("PUT", "/api/v1/settings/auto-approve", { enabled, expected_version: version }),
  schedules: async (agent) => (await request("GET", `/api/v1/schedules${agentParam(agent)}`)).schedules,
  deleteSchedule: (id) => request("DELETE", `/api/v1/schedules/${enc(id)}`, {}),
  pauseSchedule: (id, paused) => request("POST", `/api/v1/schedules/${enc(id)}/${paused ? "pause" : "resume"}`, {}),
  // The model providers' keys (agentd 0.20.0): the value goes once, never back.
  saveModelKey: (provider, value) => request("PUT", `/api/v1/model-keys/${enc(provider)}`, { value }),
  deleteModelKey: (provider) => request("DELETE", `/api/v1/model-keys/${enc(provider)}`, {}),
  secrets: async (agent) => (await request("GET", `/api/v1/secrets${agentParam(agent)}`)).secrets,
  // A key a card asked for is that card's agent's, whatever `agent` says.
  saveSecret: (name, value, label, approval, agent) =>
    request("PUT", `/api/v1/secrets/${enc(name)}${agentParam(agent)}`, { value, label, ...(approval ? { approval } : {}) }),
  deleteSecret: (name, agent) => request("DELETE", `/api/v1/secrets/${enc(name)}${agentParam(agent)}`, {}),
  // Agents the person makes (docs/project-agents.md, agentd 0.29): 404 on an
  // older desktop. `browser`: whether each one's Chrome answers, too.
  agents: (browser) => request("GET", `/api/v1/agents${browser ? "?browser=1" : ""}`),
  getAgent: (id) => request("GET", `/api/v1/agents/${enc(id)}`),
  createAgent: (agent) => request("POST", "/api/v1/agents", agent),
  updateAgent: (id, change) => request("PATCH", `/api/v1/agents/${enc(id)}`, change),
  // `confirm`: its name, as the person typed it.
  deleteAgent: (id, confirm) => request("DELETE", `/api/v1/agents/${enc(id)}`, { confirm }),
  agentBrowserFront: (id) => request("POST", `/api/v1/agents/${enc(id)}/browser/front`, {}),
  // Take over: the conversation's own Chrome (its agent's) and tab in front,
  // the tab an Action needed card kept if `action` says which.
  sessionBrowserFront: (session, action) =>
    request("POST", `/api/v1/sessions/${enc(session)}/browser/front`, action ? { action } : {}),
  // Every agent's open cards.
  pending: async () => (await request("GET", "/api/v1/pending")).cards,
  // Notifications (Web Push): the desktop's key, and the devices it notifies.
  push: () => request("GET", "/api/v1/push"),
  subscribePush: (subscription) => request("POST", "/api/v1/push/subscriptions", subscription),
  deletePush: (id) => request("DELETE", `/api/v1/push/subscriptions/${enc(id)}`, {}),
  deleteDevice: (id) => request("DELETE", `/api/v1/devices/${enc(id)}`, {}),
  testPush: (id) => request("POST", "/api/v1/push/test", id ? { id } : {}),
  access: () => request("GET", "/api/v1/access"),
  allowSite: (host) => request("POST", "/api/v1/access", { host }),
  removeSite: (host) => request("DELETE", `/api/v1/access/${enc(host)}`, {}),
};

/**
 * Streams events after `after` (Server-Sent Events over fetch, so the app
 * chooses where to resume). Calls onEvent for each; resolves when the stream
 * ends, rejects on an error or 60 s without even a keep-alive (agentd sends
 * one every 15 s).
 */
export async function stream(after, kinds, onEvent, signal) {
  const idle = new AbortController();
  const abort = () => idle.abort();
  signal?.addEventListener("abort", abort, { once: true });
  let timer = setTimeout(abort, 60_000);
  try {
    const response = await fetch(`/api/v1/events?after=${after}&kinds=${enc(kinds.join(","))}`, {
      headers: { Accept: "text/event-stream" },
      credentials: "same-origin",
      signal: idle.signal,
    });
    if (!response.ok || !response.body) throw new ApiError(response.status, `The event stream answered ${response.status}.`);
    const reader = response.body.pipeThrough(new TextDecoderStream()).getReader();
    let buffer = "";
    for (;;) {
      const { value, done } = await reader.read();
      if (done) return;
      clearTimeout(timer);
      timer = setTimeout(abort, 60_000);
      buffer += value;
      const lines = buffer.split("\n");
      buffer = lines.pop();
      for (const line of lines) {
        if (!line.startsWith("data:")) continue; // comments (keep-alives), id:, event:
        const json = line.slice(5).trim();
        if (json) onEvent(JSON.parse(json));
      }
    }
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener("abort", abort);
  }
}
