#!/usr/bin/env python3
"""A scripted stand-in for the model, for trying the web app on a Mac
(run.sh): an OpenAI-compatible /v1/chat/completions that answers from the
last user message, with no real model and no key.

- "sign in" or "action": calls needs_user (an Action needed card)
- "schedule" or "report": schedules a one-time run in two minutes (a report)
- "slow": takes 6 seconds (the working dots)
- "status site": asks to reach status.example.com (request_access: a card)
- "make a plan": writes a three-step plan with update_plan and ticks it off,
  a second per step (the plan checklist)
- "post with a plan": a plan whose steps name the page it types on and the
  command it runs (one plan card), then both, which the plan covers (no
  more cards)
- "keep checking": reads the same page over and over (the supervisor finds it
  stuck: run.sh has it check every 6 steps)
- "long job": writes a lot at each step, so that with Checkpoints on (Settings)
  agentd asks for notes; it saves them, carries on from the checkpoint and
  looks back at what was removed (run.sh makes a checkpoint come early). With
  them off it answers after eight steps
- "ask research": the main agent gives the agent named Research a job
  (tell_agent; make one in the app first), which goes at once
- "after reading, message research": reads a command's output, then messages
  Research, passing a site along: after outside content, an agent card
- "wait for research": gives Research a job and waits for its answer (which
  takes Research six seconds), then carries on with it
- photos (docs/photos.md; pick Kimi K3 first, as GLM-5.3 can't see them):
  says how many it was sent, and the words that came with them
- anything else: a Markdown answer with a table, a list and code

It also answers agentd's supervisor (a system prompt starting "(agentd
supervisor)"): stuck when the task it's shown says "keep checking", otherwise
progressing; and the summary agentd asks for when a task is stopped.
"""

import datetime
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ANSWER = """Here's how the test suite did overnight:

| Suite | Passed | Failed |
|:--|--:|--:|
| `auth` | 212 | 3 |
| `billing` | 98 | 0 |
| `api/login` | 41 | 7 |

Two things need a look:
1. **`/api/login` times out** under the new rate limiter: 7 tests hit the 5 s limit.
2. A *flaky* test in `auth`: `session refresh` passed on retry twice this week.

```bash
npm test -- --grep 'api/login'
```

I'd raise the limiter's burst size for the test environment. Want me to draft the change?"""


def plan(*statuses):
    steps = ["Read the build setup", "Port the layouts", "Build and check the site"]
    return ("update_plan", {"items": [{"step": step, "status": status} for step, status in zip(steps, statuses)]})


# Paced a second a step, so the checklist can be watched filling in.
SLOW_SCRIPTS = {"make a plan"}

# Each ends in a card that asks about text, to try editing it (but the plan's
# and the endless check's).
SCRIPTS = {
    # The main agent and the person's agents (docs/project-agents.md). The
    # messages steer clear of the triggers below: Research answers them too.
    "ask research": [("tell_agent", {"agent": "Research", "message": "Find the Pro plan's price on Acme's pricing page."})],
    "wait for research": [("tell_agent", {"agent": "Research", "message": "Take it slow: find the Team price on Acme's pricing page.",
                                           "wait": True})],
    "after reading, message research": [
        ("run_shell", {"command": "echo outside content", "summary": "Print a line"}),
        ("tell_agent", {"agent": "Research", "message": "Find what changed in the release notes.",
                        "pass": {"sites": ["acme.example"]}}),
    ],
    "make a plan": [
        plan("pending", "pending", "pending"),
        plan("in_progress", "pending", "pending"),
        plan("done", "in_progress", "pending"),
        plan("done", "done", "in_progress"),
        plan("done", "done", "done"),
    ],
    "keep checking": [("open_url", {"url": "http://form.test/form"})] + [("read_text", {})] * 39,
    "write a message": [
        ("open_url", {"url": "http://form.test/form"}),
        ("type_text", {"role": "textbox", "name": "Message Lawrence", "text": "Hello from the agent"}),
        ("read_text", {}),
    ],
    "pay without saying why": [
        ("open_url", {"url": "http://form.test/form"}),
        ("click", {"role": "button", "name": "Confirm payment"}),
    ],
    "pay the invoice": [
        ("open_url", {"url": "http://form.test/form"}),
        ("click", {"role": "button", "name": "Confirm payment", "summary": "Pay the March invoice from Acme"}),
        ("read_text", {}),
    ],
    "risky command": [("run_shell", {"command": "rm -rf ./old-build", "summary": "Clear the old build"})],
    "post with a plan": [
        ("update_plan", {"items": [
            {"step": "Open the message page", "status": "pending"},
            {"step": "Write to Lawrence", "status": "pending", "site": "form.test"},
            {"step": "Clear the old build", "status": "pending", "commands": ["rm -rf ./old-build"]},
            {"step": "Say it's done", "status": "pending"},
        ]}),
        ("open_url", {"url": "http://form.test/form"}),
        ("type_text", {"role": "textbox", "name": "Message Lawrence", "text": "Hello under the plan"}),
        ("run_shell", {"command": "rm -rf ./old-build", "summary": "Clear the old build"}),
        ("read_text", {}),
    ],
    "schedule after reading": [
        ("run_shell", {"command": "echo some outside content"}),
        ("schedule_task", {"name": "Morning check", "prompt": "Check everything", "cron": "0 8 * * *"}),
    ],
}

# A page with a message field, which run.sh's Chrome reaches as http://form.test/form.
FORM = b"""<!doctype html><title>Message Lawrence</title><p id="echo">Nothing written yet.</p>
<textarea aria-label="Message Lawrence" oninput="document.getElementById('echo').textContent = 'On the page: ' + this.value"></textarea>
<table><tr><td>Invoice for March from Acme, $120</td>
<td><button onclick="document.getElementById('echo').textContent = 'On the page: paid'">Confirm payment</button></td></tr></table>"""


SUPERVISOR = "(agentd supervisor)"
# How agentd's nudge to plan before a task's first card starts.
PLAN_FIRST = "not done yet: this needs the user's OK."
# How agentd passes on what the person added to a plan card they approved.
PLAN_NOTE = "They also wrote this with their answer."
STUCK = {"verdict": "stuck", "reason": "It has read the same page 6 times without anything changing.",
         "advice": "Stop re-reading the page."}
PROGRESSING = {"verdict": "progressing", "reason": "Making progress.", "advice": ""}

# Notifications agentd sent (Web Push, to an endpoint here: run.sh lets it with
# PUSH_DEV_ENDPOINTS). The body is encrypted for the browser, so only its size
# and the headers are kept. GET /pushes lists them.
PUSHES = []
SUMMARY = """**Done so far:** opened the page and read it several times.

**Left:** nothing on the page changed, so there was nothing more to find."""


def reply(messages, tools=(), body=None):
    body = body or {}
    first = messages[0] if messages else {}
    last_user = next((m for m in reversed(messages) if m.get("role") == "user"), {})
    text = last_user.get("content") if isinstance(last_user.get("content"), str) else json.dumps(last_user.get("content"))
    # agentd's supervisor, checking on a task: a verdict as JSON.
    if first.get("role") == "system" and str(first.get("content", "")).startswith(SUPERVISOR):
        verdict = STUCK if "keep checking" in (text or "").lower() else PROGRESSING
        return {"role": "assistant", "content": json.dumps(verdict)}
    # A task stopped (or out of time): what's done and what's left, in words
    # (agentd's note says so; it no longer turns the tools off for it).
    if (text or "").startswith("(agentd)") and "You can't use tools any more." in text:
        return {"role": "assistant", "content": SUMMARY}
    # The task's own request: agentd's notes to the model (a nudge, the user's
    # "keep going" on a stuck card) don't change what it's doing.
    def own(m):
        return m.get("role") == "user" and not str(m.get("content", "")).startswith("(agentd)")
    request = next((m for m in reversed(messages) if own(m)), last_user)
    text = request.get("content") if isinstance(request.get("content"), str) else json.dumps(request.get("content"))
    # The user's own words: after "I'm done", agentd adds where the task that
    # asked for them had got to (its plan and calls), which isn't a request.
    text = (text or "").split("\n\n(agentd)")[0].lower()
    after_tool = messages and messages[-1].get("role") == "tool"
    # Photos (docs/photos.md): how many came, this message's and earlier ones
    # agentd still attaches, so a follow-up shows they're kept.
    photos = sum(
        1 for m in messages if isinstance(m.get("content"), list)
        for part in m["content"] if isinstance(part, dict) and part.get("type") == "image_url"
    )
    if photos and not after_tool:
        said = request.get("content") if isinstance(request.get("content"), str) else ""
        words = f" with “{said.strip()}”" if said and not said.startswith("(agentd)") else " with no words"
        return {"role": "assistant", "content": (
            f"I can see {photos} photo{'' if photos == 1 else 's'}{words}. "
            "(This is the stand-in model: it can't tell what's in them.)"
        )}
    if "long job" in text:
        return long_job(messages, str(last_user.get("content", "")))
    # agentd asked to plan before the first card: this is the only thing that
    # needs an OK, so the same call again (what a model would do).
    if after_tool and str(messages[-1].get("content", "")).startswith(PLAN_FIRST):
        again = next(m for m in reversed(messages) if m.get("role") == "assistant" and m.get("tool_calls"))
        return call(again["tool_calls"][0]["function"]["name"], json.loads(again["tool_calls"][0]["function"]["arguments"]))
    # Calls one after another, each once the last one has answered (the
    # nudge to plan doesn't count).
    done = 0
    for message in reversed(messages):
        if own(message):
            break
        done += message.get("role") == "tool" and not str(message.get("content", "")).startswith(PLAN_FIRST)
    for trigger, steps in SCRIPTS.items():
        if trigger in text and done < len(steps):
            if trigger in SLOW_SCRIPTS:
                time.sleep(1)
            return call(*steps[done])
    if after_tool:
        result = str(messages[-1].get("content", ""))[:300]
        # What the person added to a plan card, as agentd passed it on.
        added = ""
        for message in reversed(messages):
            if own(message):
                break
            content = str(message.get("content", ""))
            if message.get("role") == "tool" and PLAN_NOTE in content:
                added = f" Your note: {content.split(PLAN_NOTE, 1)[1].split(':', 1)[1].strip()[:200]}"
        return {"role": "assistant", "content": f"Done. The tool said: {result}{added}"}
    if "slow" in text:
        time.sleep(6)
    if "status site" in text:
        return call("request_access", {"hosts": ["status.example.com"], "why": "To read the status page's API for the incident timeline."})
    if "sign in" in text or "action" in text:
        return call("needs_user", {"reason": "Sign in to Gmail so I can read your inbox."})
    if "schedule" in text or "report" in text:
        at = (datetime.datetime.now() + datetime.timedelta(minutes=2)).strftime("%Y-%m-%d %H:%M")
        return call("schedule_task", {"name": "Status check", "prompt": "Check the status page for new incidents since the last check.", "at": at})
    return {"role": "assistant", "content": ANSWER}


# agentd's request for notes, and its checkpoint (checkpoint.rs).
ASK = "(agentd) This conversation has grown long"
CHECKPOINT = "(agentd) Checkpoint"
READING = "Reading the release notes, one section at a time, and thinking about what each change means. " * 25


def long_job(messages, said):
    """A task that writes a lot: notes when agentd asks, then on from the checkpoint."""
    if said.startswith(ASK):
        return call("save_progress", {"notes": (
            "Sections 1 to 3 of the release notes are read: nothing in them breaks the build. The changelog is "
            "at https://example.com/changelog. Next: check what was read once more, then sum up.")})
    if said.startswith(CHECKPOINT):
        if messages[-1].get("role") == "tool":
            found = "my earlier reading" if "removed entries match" in str(messages[-1].get("content", "")) else "nothing"
            return {"role": "assistant", "content": f"Done after a checkpoint. Looking back found: {found}."}
        return call("look_back", {"query": "release notes"})
    # With Checkpoints off agentd never asks: the job ends on its own.
    if sum(m.get("role") == "tool" for m in messages) >= 8:
        return {"role": "assistant", "content": "Done, with no checkpoint: turn Checkpoints on in Settings to see one."}
    return {**call("list_schedules", {}), "content": READING}


def call(name, args):
    return {
        "role": "assistant", "content": "",
        "tool_calls": [{"id": f"call_{int(time.time() * 1000)}", "type": "function",
                        "function": {"name": name, "arguments": json.dumps(args)}}],
    }


class Handler(BaseHTTPRequestHandler):
    def send_json(self, value):
        data = json.dumps(value).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/pushes":
            self.send_json(PUSHES)
        elif self.path == "/v1/models":
            # agentd checks a key pasted in the app here: "bad" anywhere in it is refused.
            if "bad" in self.headers.get("Authorization", "") or not self.headers.get("Authorization"):
                self.send_error(401)
            else:
                self.send_json({"data": [{"id": "zai-org/GLM-5.3"}]})
        elif self.path == "/form":
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(FORM)))
            self.end_headers()
            self.wfile.write(FORM)
        else:
            self.send_error(404)

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.path.startswith("/push/"):
            PUSHES.append({
                "name": self.path[len("/push/"):],
                "content_encoding": self.headers.get("Content-Encoding", ""),
                "ttl": self.headers.get("TTL", ""),
                "urgency": self.headers.get("Urgency", ""),
                "authorization": self.headers.get("Authorization", "")[:12],
                "length": len(raw),
            })
            self.send_response(201)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        body = json.loads(raw)
        message = reply(body.get("messages", []), body.get("tools", []), body)
        answer = {
            "id": "fake", "object": "chat.completion", "model": body.get("model", "fake"),
            "choices": [{"index": 0, "message": message,
                         "finish_reason": "tool_calls" if message.get("tool_calls") else "stop"}],
            "usage": {"prompt_tokens": 1000, "completion_tokens": 200, "total_tokens": 1200},
        }
        self.send_json(answer)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8091
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
