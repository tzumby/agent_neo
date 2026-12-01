// Agents the person makes, one per project (docs/project-agents.md): each
// with its own conversations, memory, schedules, keys and Chrome. The main
// agent is the desktop's own. Pure, so node can test it.

import { MAIN } from "./conversations.js";

/** agentd's colours (agents.rs), in its order. app.css draws each ([data-color]). */
export const COLORS = [
  "red", "orange", "amber", "yellow", "lime", "green", "teal", "cyan", "blue", "indigo", "purple", "pink",
];

/** The colour to draw an agent in: its own, or "main" (the main agent has none). */
export function colorOf(agent) {
  return COLORS.includes(agent?.color) ? agent.color : "main";
}

/** A colour no agent has yet (the first, if all are taken). */
export function freeColor(agents) {
  const taken = new Set((agents || []).map((a) => a.color));
  return COLORS.find((name) => !taken.has(name)) || COLORS[0];
}

export function isMain(agent) {
  return !agent || agent === MAIN || agent.id === MAIN;
}

/** The conversation an agent opens on: main for the main agent. */
export function homeOf(agent) {
  return isMain(agent) ? MAIN : agent.home_session || MAIN;
}

/** The agent whose home conversation `session` is, if any. */
export function agentHomedAt(agents, session) {
  return (agents || []).find((a) => homeOf(a) === session) || null;
}

/** The switcher's badge: working › needs you › paused › queued; null when idle. */
export function agentBadge(agent) {
  if (!agent) return null;
  if (agent.state === "working") return { tone: "working", text: "Working" };
  if (agent.state === "waiting" || agent.needs_you) return { tone: "needs", text: "Needs you" };
  if (agent.state === "paused") return { tone: "paused", text: "Paused" };
  if (agent.state === "queued") return { tone: "queued", text: "Queued" };
  return null;
}

/**
 * What's wrong with a name for a new agent (or a renamed one, `self` being
 * its id), in words; null when it's fine. agentd checks again (agents.rs).
 */
export function nameProblem(name, agents, self = null) {
  const trimmed = String(name || "").trim();
  if (!trimmed) return "Give it a name.";
  if ([...trimmed].length > 40) return "A name is at most 40 characters.";
  if (/[\u0000-\u001f\u007f]/.test(trimmed)) return "A name is one line.";
  const lower = trimmed.toLowerCase();
  if ((agents || []).some((a) => a.id !== self && String(a.name).toLowerCase() === lower)) {
    return `There's already an agent named ${trimmed}.`;
  }
  return null;
}

/** Whether the desktop shows agents at all: it has room for them, or has some. */
export function showsAgents(agents, slots) {
  return (agents || []).length > 1 || (slots?.total || 0) > 0;
}
