// node --test apps/web/test: agents the person makes (docs/project-agents.md):
// the switcher's helpers, the agent parameter on requests, and the store
// following the agent whose conversation is open.
import assert from "node:assert/strict";
import { test } from "node:test";

import { COLORS, agentBadge, agentHomedAt, colorOf, freeColor, homeOf, isMain, nameProblem, showsAgents } from "../public/assets/js/agents.js";
import { ApiError, agentParam } from "../public/assets/js/api.js";
import { MAIN } from "../public/assets/js/conversations.js";
import { Store } from "../public/assets/js/store.js";

const main = { id: MAIN, name: "Main", color: null, home_session: MAIN, state: "idle", needs_you: null };
const research = { id: "a1", name: "Research", color: "teal", home_session: "h1", state: "idle", needs_you: null };
const books = { id: "a2", name: "Books", color: "amber", home_session: "h2", state: "waiting", needs_you: "approval" };

test("colours, homes and badges", () => {
  assert.equal(COLORS.length, 12, "agentd's twelve");
  assert.equal(colorOf(research), "teal");
  assert.equal(colorOf(main), "main", "the main agent has none of its own");
  assert.equal(colorOf({ color: "chartreuse" }), "main");
  assert.equal(freeColor([main, { color: "red" }, { color: "orange" }]), "amber");
  assert.equal(freeColor(COLORS.map((color) => ({ color }))), "red", "all taken: the first");
  assert.equal(homeOf(main), MAIN);
  assert.equal(homeOf(research), "h1");
  assert.equal(agentHomedAt([main, research], "h1"), research);
  assert.equal(agentHomedAt([main, research], "c9"), null);
  assert.ok(isMain(MAIN) && isMain(main) && !isMain(research));
  assert.equal(agentBadge(research), null);
  assert.deepEqual(agentBadge(books), { tone: "needs", text: "Needs you" });
  assert.deepEqual(agentBadge({ ...books, state: "working" }), { tone: "working", text: "Working" }, "working comes first");
  assert.deepEqual(agentBadge({ state: "idle", needs_you: "action" }), { tone: "needs", text: "Needs you" });
});

test("names: one line, at most 40 characters, not another agent's", () => {
  assert.equal(nameProblem("Travel", [main, research]), null);
  assert.match(nameProblem("  ", []), /name/);
  assert.match(nameProblem("x".repeat(41), []), /40/);
  assert.match(nameProblem("two\nlines", []), /one line/);
  assert.match(nameProblem("research", [main, research]), /already/, "ignoring case");
  assert.match(nameProblem("main", [main]), /already/, "the main agent's too");
  assert.equal(nameProblem("Research", [main, research], "a1"), null, "its own name, renaming");
});

test("agents show where the desktop has room or has some", () => {
  assert.ok(!showsAgents([main], { total: 0, free: 0 }));
  assert.ok(!showsAgents([], null));
  assert.ok(showsAgents([main], { total: 5, free: 5 }));
  assert.ok(showsAgents([main, research], { total: 0, free: 0 }));
});

test("the agent parameter: only for an agent the person made", () => {
  assert.equal(agentParam(MAIN), "");
  assert.equal(agentParam(undefined), "");
  assert.equal(agentParam("a1"), "?agent=a1");
  assert.equal(agentParam("a 1", false), "&agent=a%201");
});

/** A stand-in desktop with agents: each agent's conversations, and what was asked of it. */
function desktop({ older = false } = {}) {
  const calls = [];
  const lists = {
    [MAIN]: [{ id: MAIN, title: "", agent: MAIN }, { id: "c1", title: "Trip", agent: MAIN }],
    a1: [{ id: "h1", title: "Research", agent: "a1" }, { id: "r2", title: "Pricing", agent: "a1" }],
  };
  const api = {
    calls,
    agentList: [main, research],
    async status() {
      return {};
    },
    async agents() {
      calls.push(["agents"]);
      if (older) throw new ApiError(404, "Not found");
      return { agents: api.agentList, slots: { total: 5, free: 4 } };
    },
    async sessions(archived, agent) {
      calls.push(["sessions", agent ?? MAIN]);
      return { sessions: archived ? [] : lists[agent ?? MAIN] || [], running_limit: 3 };
    },
    async getSession(id) {
      calls.push(["getSession", id]);
      const found = Object.values(lists).flat().find((s) => s.id === id);
      if (!found) throw new ApiError(404, "No such conversation");
      return found;
    },
    async createSession(agent) {
      calls.push(["createSession", agent]);
      return { id: "new1", title: "", agent };
    },
    async page() {
      return { events: [], more: false, last_seq: 0 };
    },
  };
  return api;
}

async function connected(api) {
  const store = new Store(api);
  await store.loadAgents();
  await store.loadSessions();
  store.ready = true;
  return store;
}

const settle = () => new Promise((resolve) => setTimeout(resolve, 0));

test("opening an agent's conversation shows that agent: its list, and new conversations are its", async () => {
  const api = desktop();
  const store = await connected(api);
  assert.equal(store.agent, MAIN);
  assert.deepEqual(store.sessions.map((s) => s.id), [MAIN, "c1"]);
  // Its home conversation (the switcher's link): known from the agents list.
  store.open("h1");
  assert.equal(store.agent, "a1");
  assert.equal(store.currentAgent.name, "Research");
  await settle();
  assert.deepEqual(store.sessions.map((s) => s.id), ["h1", "r2"]);
  assert.deepEqual(api.calls.filter((c) => c[0] === "sessions").at(-1), ["sessions", "a1"]);
  await store.createSession();
  assert.deepEqual(api.calls.at(-1), ["createSession", "a1"]);
  // Back to the main agent's.
  store.open(MAIN);
  assert.equal(store.agent, MAIN);
  await settle();
  assert.deepEqual(store.sessions.map((s) => s.id), [MAIN, "c1"]);
});

test("a link to another agent's conversation finds its agent", async () => {
  const api = desktop();
  const store = await connected(api);
  store.open("r2"); // not its home, not in the main agent's list
  await settle();
  assert.equal(store.agent, "a1");
  await settle();
  assert.ok(store.sessions.some((s) => s.id === "r2"));
});

test("the agent on screen deleted (here or elsewhere): back to the main agent", async () => {
  const api = desktop();
  const store = await connected(api);
  const notices = [];
  store.onNotice((text) => notices.push(text));
  store.open("h1");
  await settle();
  store.receive({ seq: 1, kind: "agent.deleted", data: { id: "a1" } });
  assert.equal(store.agent, MAIN);
  assert.equal(store.currentId, MAIN);
  assert.ok(!store.agents.some((a) => a.id === "a1"));
  assert.deepEqual(notices, ["That agent was deleted."]);
  // Deleted while this device was away: the next list says so.
  const other = await connected(desktop());
  other.open("h1");
  await settle();
  api.agentList = [main];
  other.api.agentList = [main];
  await other.loadAgents();
  assert.equal(other.agent, MAIN);
});

test("a desktop from before agents: everything is the main agent's", async () => {
  const api = desktop({ older: true });
  const store = await connected(api);
  assert.equal(store.agentsSupported, false);
  assert.deepEqual(store.agents, []);
  store.open("c1");
  assert.equal(store.agent, MAIN);
  assert.deepEqual(api.calls.filter((c) => c[0] === "sessions"), [["sessions", MAIN]]);
});

test("the desktop's apps an agent can be allowed: none when agentd doesn't say", async () => {
  const api = desktop();
  const store = await connected(api);
  assert.deepEqual(store.desktopApps, [], "an agentd from before the grant");
  api.agents = async () => ({ agents: [main, { ...research, apps: ["Slack"] }], slots: { total: 5, free: 4 }, desktop_apps: ["Mousepad", "Slack"] });
  await store.loadAgents();
  assert.deepEqual(store.desktopApps, ["Mousepad", "Slack"]);
  assert.deepEqual(store.agentInfo("a1").apps, ["Slack"]);
  api.agents = async () => ({ agents: [main], slots: { total: 5, free: 5 }, desktop_apps: null });
  await store.loadAgents();
  assert.deepEqual(store.desktopApps, []);
  assert.deepEqual((await connected(desktop({ older: true }))).desktopApps, [], "a desktop from before agents");
});

test("the main agent's jobs in the chat: its card, the job's row, and its message in the job", async () => {
  const { Timeline, coveredWords } = await import("../public/assets/js/timeline.js");
  const t = new Timeline();
  t.apply({ seq: 1, kind: "approval.requested", data: {
    id: "c1", task: "t1", kind: "agent", to: "a1", to_name: "Research", message: "Check the prices", job: null,
    pass: { sites: ["acme.example"], commands: false }, tainted: true, editable: true,
    for_task: "messages to Research, passing along clicks, typing and keys on acme.example",
  } });
  const card = t.visible()[0];
  assert.equal(card.kind, "agent");
  assert.deepEqual(card.agentMsg, { to: "a1", name: "Research", message: "Check the prices", job: null, pass: { sites: ["acme.example"], commands: false } });
  assert.ok(card.tainted && card.editable && card.forTask.startsWith("messages to Research"));
  t.apply({ seq: 2, kind: "agent.job", data: { task: "t1", to: "a1", to_name: "Research", job: "j1", message: "Check the prices", queued: false } });
  const job = t.visible().find((i) => i.type === "job");
  assert.deepEqual([job.name, job.job, job.queued], ["Research", "j1", false]);
  // In the job's own conversation: the main agent's words, not the person's.
  const jobChat = new Timeline();
  jobChat.apply({ seq: 3, kind: "message", data: { role: "user", text: "Check the prices", task: "t2", from: "main" } });
  assert.equal(jobChat.visible()[0].fromMain, true);
  // A message the plan covered: a line, with the message to unfold.
  t.apply({ seq: 4, kind: "approval.plan", data: { task: "t1", card: { kind: "agent", to: "a1", to_name: "Research", message: "And the plans", summary: "Message Research" } } });
  const covered = t.visible().find((i) => i.type === "covered");
  assert.deepEqual(coveredWords(covered), { where: "", what: "Message Research", code: false, more: true });
});

test("a plan step for an agent: its needs are that agent's, and the summary says so", async () => {
  const { planCovers, planPhrases } = await import("../public/assets/js/timeline.js");
  const steps = [
    { step: "Read the log", status: "pending", site: "logs.example" },
    { step: "Have Research file it", status: "pending", agent: "Research", agent_id: "a1", site: "acme.example", shell: true },
  ];
  const covers = { sites: ["logs.example"], agents: { a1: { name: "Research", sites: ["acme.example"], shell: true } } };
  const covered = planCovers(covers, steps);
  assert.deepEqual(covered.sites, ["logs.example"], "Research's site isn't the main agent's");
  assert.equal(covered.shell, false);
  assert.deepEqual(covered.agents, [{ name: "Research", sites: ["acme.example"], shell: true }]);
  const phrases = planPhrases(covered);
  const research = phrases.find((phrase) => phrase.lead === "messaging Research");
  assert.deepEqual(research.also, ["click, type and press keys on acme.example", "run commands that would ask"]);
  // Its step taken off: nothing for Research.
  assert.equal(planCovers(covers, steps.slice(0, 1)).agents, undefined);
});

test("waiting on a job: still working, waiting for that agent, until it's answered or given up", async () => {
  const { Timeline, jobState } = await import("../public/assets/js/timeline.js");
  const t = new Timeline();
  t.apply({ seq: 1, kind: "task.started", ts: 100, data: { task: "t1" } });
  t.apply({ seq: 2, kind: "agent.job", data: { task: "t1", to: "a1", to_name: "Research", job: "j1", message: "Find the price", queued: true, wait: true } });
  t.apply({ seq: 3, kind: "task.paused", data: { task: "t1", wait: "w1", to: "a1", to_name: "Research", job: "j1" } });
  assert.equal(t.busy, true, "Stop stays on hand");
  assert.deepEqual(t.waitingFor, { name: "Research", job: "j1" });
  const job = t.visible().find((i) => i.type === "job");
  assert.equal(job.wait, true);
  assert.equal(jobState(job), " (waiting its turn)");
  t.apply({ seq: 4, kind: "agent.waited", data: { task: "t1", id: "w1", job: "j1", status: "done" } });
  t.apply({ seq: 5, kind: "task.resumed", data: { task: "t1" } });
  assert.equal(t.waitingFor, null);
  assert.equal(t.busy, true);
  assert.equal(jobState(t.visible().find((i) => i.type === "job")), "", "answered");
  // A card, by contrast, frees the chat.
  t.apply({ seq: 6, kind: "task.paused", data: { task: "t1", approval: "c1" } });
  assert.equal(t.busy, false);
  assert.equal(t.waitingFor, null);

  // Stop gives the wait up: the row says so.
  const u = new Timeline();
  u.apply({ seq: 1, kind: "task.started", data: { task: "t2" } });
  u.apply({ seq: 2, kind: "agent.job", data: { task: "t2", to: "a1", to_name: "Research", job: "j2", message: "Send it", queued: false, wait: true } });
  u.apply({ seq: 3, kind: "task.paused", data: { task: "t2", wait: "w2", to_name: "Research", job: "j2" } });
  u.apply({ seq: 4, kind: "agent.waited", data: { task: "t2", id: "w2", job: "j2", status: "given_up" } });
  u.apply({ seq: 5, kind: "task.finished", data: { task: "t2", status: "cancelled" } });
  assert.equal(u.busy, false);
  assert.equal(u.waitingFor, null);
  assert.equal(jobState(u.visible().find((i) => i.type === "job")), " (stopped waiting)");
});
