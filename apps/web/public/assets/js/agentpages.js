// The agents' pages (docs/project-agents.md): New agent, an agent's own page
// (what it's for, its browser, delete), and Needs you, every agent's open
// cards in one list.

import { COLORS, colorOf, freeColor, homeOf, isMain, nameProblem } from "./agents.js";
import { MAIN, chatHash } from "./conversations.js";
import { busyButton, fill, h, icon, when } from "./dom.js";

const COLOR_WORDS = {
  red: "Red", orange: "Orange", amber: "Amber", yellow: "Yellow", lime: "Lime", green: "Green",
  teal: "Teal", cyan: "Cyan", blue: "Blue", indigo: "Indigo", purple: "Purple", pink: "Pink",
};

/** A row of colour swatches (radio buttons); `value()` is the one picked. */
function colorPicker(chosen, name) {
  const swatches = COLORS.map((color) => {
    const input = h("input", { type: "radio", name, value: color, checked: color === chosen, "aria-label": COLOR_WORDS[color] });
    return h("label", { class: "swatch", dataset: { color }, title: COLOR_WORDS[color] }, input);
  });
  const el = h("div", { class: "swatches", role: "radiogroup", "aria-label": "Colour" }, swatches);
  return { el, value: () => el.querySelector("input:checked")?.value || chosen };
}

/** The dot an agent is drawn with. */
export function agentDot(agent) {
  return h("span", { class: "agent-dot", dataset: { color: colorOf(agent) }, "aria-hidden": "true" });
}

// --- New agent ---------------------------------------------------------------------

export function mountNewAgent(store, view) {
  const body = view.querySelector(".page-body");

  function render() {
    const slots = store.slots || { total: 0, free: 0 };
    if (store.agentsSupported === false) {
      fill(body, h("p", { class: "muted" }, "This desktop's agentd is older than agents. Deploy it again to make some."));
      return;
    }
    if (!slots.free) {
      fill(body,
        h("p", { class: "lede" }, slots.total
          ? `All ${slots.total} of this desktop's agent slots are in use. Delete an agent to make another.`
          : "This desktop has no room for agents: its deployment sets agentd_agent_slots to 0."),
        h("p", null, h("a", { class: "button", href: "#/chat" }, "Back to the chat")));
      return;
    }
    const name = h("input", { class: "field", maxlength: "40", placeholder: "Research", "aria-label": "Name", autocomplete: "off" });
    const purpose = h("input", { class: "field", maxlength: "200", placeholder: "Market research for Acme", "aria-label": "What it's for" });
    const colors = colorPicker(freeColor(store.agents), "new-agent-color");
    const problem = h("p", { class: "error", hidden: true });
    const make = h("button", { class: "button button-primary", type: "submit" }, "Make the agent");
    const form = h("form", { class: "key-form agent-form" },
      h("label", { class: "label" }, "Name", name),
      h("div", { class: "label" }, "Colour", colors.el),
      h("label", { class: "label" }, "What it's for", purpose),
      h("p", { class: "muted" }, "It's told this, and it's how the main agent will know which agent does what."),
      problem,
      h("div", { class: "card-actions" }, make));
    const say = (text) => {
      problem.hidden = !text;
      problem.textContent = text || "";
    };
    form.addEventListener("submit", (event) => {
      event.preventDefault();
      const wrong = nameProblem(name.value, store.agents);
      if (wrong) {
        say(wrong);
        return name.focus();
      }
      say(null);
      busyButton(make, async () => {
        make.textContent = "Starting its browser…";
        try {
          const made = await store.createAgent({ name: name.value.trim(), color: colors.value(), purpose: purpose.value.trim() });
          store.notice(`${made.name} is ready. Sign it in to its project's accounts with Open browser.`);
          location.hash = chatHash(homeOf(made));
        } catch (error) {
          say(error.message);
          make.textContent = "Make the agent";
        }
      });
    });
    fill(body,
      h("p", { class: "lede" },
        "An agent for one project: its own conversations, memory, schedules and keys, and a Chrome of its own, so it signs in to that project's accounts and no others. ",
        `${slots.free} of ${slots.total} ${slots.total === 1 ? "slot is" : "slots are"} free.`),
      form);
    name.focus();
  }

  return { enter: render };
}

// --- An agent's page ------------------------------------------------------------------

export function mountAgent(store, view, { onTitle }) {
  const body = view.querySelector(".page-body");
  let browser = null; // "up", "down" or null while asking
  let shownFor = null;

  async function checkBrowser(id) {
    browser = null;
    try {
      browser = (await store.api.getAgent(id)).browser || null;
    } catch {
      browser = "down";
    }
    if (shownFor === id) render();
  }

  function render() {
    const agent = store.currentAgent;
    if (!agent || isMain(agent)) {
      fill(body, h("p", { class: "muted" }, store.agentsSupported === true ? "Pick an agent first." : "Loading…"));
      return;
    }
    onTitle(agent.name);
    // Typing: not redrawn under the person's fingers.
    if (body.contains(document.activeElement) && document.activeElement.matches("input")) return;
    fill(body,
      h("div", { class: "page-head" },
        h("p", { class: "lede agent-lede" }, agentDot(agent), agent.purpose || "No purpose given."),
        h("a", { class: "button", href: chatHash(homeOf(agent)) }, icon("chat"), "Chat")),
      browserSection(agent),
      appsSection(agent),
      allowanceSection(agent),
      aboutSection(agent),
      deleteSection(agent));
  }

  function browserSection(agent) {
    const open = h("button", { class: "button button-primary", type: "button" }, icon("desktop"), "Open browser");
    open.addEventListener("click", () => busyButton(open, async () => {
      try {
        await store.api.agentBrowserFront(agent.id);
        location.hash = "#/desktop";
      } catch (error) {
        store.notice(error.message);
      }
    }));
    const state = browser === "up" ? "Its Chrome is running." : browser === "down" ? "Its Chrome isn't answering." : "Checking its Chrome…";
    return h("section", { class: "settings-group" },
      h("h2", { class: "page-h2" }, "Its browser"),
      h("p", { class: "muted agent-text" },
        `${agent.name} has a Chrome of its own, with its own sign-ins and cookies. Open it on the desktop to sign in to this project's accounts (a Gmail of its own, say). The main agent's Chrome and the other agents' never see them. `,
        h("span", { class: browser === "down" ? "error" : "strong" }, state)),
      h("div", { class: "card-actions card-actions-start" }, open));
  }

  // The desktop's apps it may read and ask to use (§7.5). The main agent uses them all.
  function appsSection(agent) {
    const offered = store.desktopApps;
    if (!offered.length) return null;
    const apps = Array.isArray(agent.apps) ? agent.apps : [];
    const boxes = offered.map((app) => h("input", { type: "checkbox", checked: apps.includes(app) }));
    const problem = h("p", { class: "error", hidden: true });
    // Every box each time: the list replaces the one agentd has.
    const save = (box) => busyButton(box, async () => {
      try {
        await store.updateAgent(agent.id, { apps: offered.filter((_, i) => boxes[i].checked) });
        problem.hidden = true;
        document.activeElement?.blur();
        render();
      } catch (error) {
        box.checked = !box.checked;
        problem.hidden = false;
        problem.textContent = error.message;
      }
    });
    boxes.forEach((box) => box.addEventListener("change", () => save(box)));
    return h("section", { class: "settings-group" },
      h("h2", { class: "page-h2" }, "Desktop apps it may use"),
      h("p", { class: "muted agent-text" },
        `${agent.name} may read the windows of the apps you tick here and ask to use them: every click and keystroke still asks you on a card, or comes under a plan you approve. These apps are signed in to your own accounts, not only this project's, so ${agent.name} sees what's in them. Its own Chrome stays its own.`),
      offered.map((app, i) => h("label", { class: "toggle" }, boxes[i], h("span", null, app))),
      problem);
  }

  // Sites it may click, type and press keys on without asking (§7.3).
  function allowanceSection(agent) {
    const sites = Array.isArray(agent.allowance?.sites) ? agent.allowance.sites : [];
    const problem = h("p", { class: "error", hidden: true });
    const save = (next) => busyButton(add, async () => {
      try {
        await store.updateAgent(agent.id, { allowance: { sites: next } });
        problem.hidden = true;
        document.activeElement?.blur();
        render();
      } catch (error) {
        problem.hidden = false;
        problem.textContent = error.message;
      }
    });
    const host = h("input", { class: "field mono", placeholder: "mail.google.com", spellcheck: "false", autocapitalize: "off", "aria-label": "Site" });
    const add = h("button", { class: "button", type: "submit" }, "Allow site");
    const form = h("form", { class: "key-form" }, h("label", { class: "label" }, "Allow another site", host), problem, h("div", { class: "card-actions" }, add));
    form.addEventListener("submit", (event) => {
      event.preventDefault();
      const value = host.value.trim();
      if (!value) return host.focus();
      save([...sites, value]);
    });
    const rows = sites.map((site) => {
      const remove = h("button", { class: "button button-quiet", type: "button" }, "Remove");
      remove.addEventListener("click", () => save(sites.filter((s) => s !== site)));
      return h("li", { class: "list-row" }, h("div", { class: "list-main" }, h("p", null, h("code", { class: "md-chip" }, site))),
        h("div", { class: "list-actions" }, remove));
    });
    return h("section", { class: "settings-group" },
      h("h2", { class: "page-h2" }, "May act without asking on"),
      h("p", { class: "muted agent-text" },
        `On these sites, ${agent.name} clicks, types and presses keys without a card first, in its conversations and the main agent's jobs (not its scheduled tasks), also after it has read a page or an email. Each site covers the rest of its domain. Only its own Chrome, so only this project's accounts. Commands, keys and anything else still ask.`),
      rows.length ? h("ul", { class: "list" }, rows) : h("p", { class: "muted" }, "None: everything asks you."),
      form);
  }

  function aboutSection(agent) {
    const name = h("input", { class: "field", value: agent.name, maxlength: "40", "aria-label": "Name" });
    const purpose = h("input", { class: "field", value: agent.purpose || "", maxlength: "200", "aria-label": "What it's for" });
    const colors = colorPicker(colorOf(agent), `agent-color-${agent.id}`);
    const problem = h("p", { class: "error", hidden: true });
    const save = h("button", { class: "button", type: "submit" }, "Save");
    const form = h("form", { class: "key-form agent-form" },
      h("label", { class: "label" }, "Name", name),
      h("div", { class: "label" }, "Colour", colors.el),
      h("label", { class: "label" }, "What it's for", purpose),
      problem,
      h("div", { class: "card-actions" }, save));
    form.addEventListener("submit", (event) => {
      event.preventDefault();
      const wrong = nameProblem(name.value, store.agents, agent.id);
      problem.hidden = !wrong;
      problem.textContent = wrong || "";
      if (wrong) return name.focus();
      busyButton(save, async () => {
        try {
          await store.updateAgent(agent.id, { name: name.value.trim(), color: colors.value(), purpose: purpose.value.trim() });
          store.notice("Saved.");
          document.activeElement?.blur();
          render();
        } catch (error) {
          problem.hidden = false;
          problem.textContent = error.message;
        }
      });
    });
    return h("section", { class: "settings-group" }, h("h2", { class: "page-h2" }, "About it"), form);
  }

  function deleteSection(agent) {
    const typed = h("input", { class: "field", placeholder: agent.name, "aria-label": `Type ${agent.name} to delete it`, autocomplete: "off" });
    const remove = h("button", { class: "button button-danger", type: "submit", disabled: true }, `Delete ${agent.name}`);
    const problem = h("p", { class: "error", hidden: true });
    typed.addEventListener("input", () => {
      remove.disabled = typed.value.trim().toLowerCase() !== agent.name.toLowerCase();
    });
    const form = h("form", { class: "key-form" },
      h("p", null,
        `Deleting ${agent.name} deletes its conversations, memory, schedules and keys, and its Chrome's profile with every sign-in in it. It can't be undone.`),
      h("label", { class: "label" }, `Type ${agent.name} to delete it`, typed),
      problem,
      h("div", { class: "card-actions" }, remove));
    form.addEventListener("submit", (event) => {
      event.preventDefault();
      if (remove.disabled) return;
      busyButton(remove, async () => {
        try {
          await store.deleteAgent(agent.id, typed.value.trim());
          store.notice(`Deleted ${agent.name}.`);
          location.hash = "#/chat";
        } catch (error) {
          problem.hidden = false;
          problem.textContent = error.message;
        }
      });
    });
    return h("section", { class: "settings-group" }, h("h2", { class: "page-h2" }, "Delete"), form);
  }

  let last = null;
  store.subscribe(() => {
    if (view.hidden) return;
    const agent = store.currentAgent;
    const key = JSON.stringify(agent);
    if (key === last) return;
    last = key;
    if (agent && agent.id !== shownFor) {
      shownFor = agent.id;
      checkBrowser(agent.id);
    }
    render();
  });
  return {
    enter() {
      last = null;
      shownFor = store.agent;
      render();
      if (store.agent !== MAIN) checkBrowser(store.agent);
    },
  };
}

// --- Needs you ------------------------------------------------------------------------

const CARD_WORDS = {
  shell: "A command to approve",
  browser: "A step in the browser to approve",
  app: "A step in an app to approve",
  secret: "A key it needs",
  access: "A site it needs",
  plan: "A plan to approve",
  stuck: "It may be stuck",
  action: "Needs you on the desktop",
  install: "An app to install",
};

export function mountNeeds(store, view) {
  const body = view.querySelector(".page-body");

  function render() {
    const cards = store.pending;
    if (cards === null) {
      fill(body, h("p", { class: "muted" }, "Loading…"));
      return;
    }
    if (!cards.length) {
      fill(body, h("p", { class: "lede" }, "Nothing needs you. When any agent asks for your OK, a key or a hand on the desktop, it's here."));
      return;
    }
    const byAgent = new Map();
    for (const card of cards) {
      const key = card.agent || MAIN;
      if (!byAgent.has(key)) byAgent.set(key, []);
      byAgent.get(key).push(card);
    }
    fill(body,
      h("p", { class: "lede" }, "Every agent's open cards, newest first. Each opens its conversation, where you answer it."),
      [...byAgent.entries()].map(([id, list]) => {
        const agent = store.agentInfo(id) || { id, name: list[0].agent_name || "An agent" };
        return h("section", { class: "settings-group" },
          h("h2", { class: "page-h2 agent-lede" }, agentDot(agent), isMain(agent) ? "Main agent" : agent.name),
          h("ul", { class: "list" }, list.map((card) =>
            h("li", { class: "list-row" },
              h("div", { class: "list-main" },
                h("p", { class: "strong" }, CARD_WORDS[card.kind] || "Waiting for you"),
                card.summary ? h("p", null, card.summary) : null,
                Number.isFinite(card.created) ? h("p", { class: "muted" }, when(card.created * 1000)) : null),
              h("div", { class: "list-actions" }, h("a", { class: "button", href: chatHash(card.session) }, "Open"))))));
      }));
  }

  store.subscribe(() => !view.hidden && render());
  return {
    enter() {
      render();
      store.loadPending();
    },
  };
}
