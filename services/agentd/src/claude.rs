//! Claude through Anthropic's Messages API, over raw HTTP (Rust has no
//! official SDK). The rest of agentd speaks the OpenAI-style chat format it
//! uses with Together, so a request is translated here on the way out and the
//! reply on the way back (llm.rs). A reply's content blocks travel with its
//! message in the task's history (`claude_content`) and go back verbatim, so
//! thinking blocks keep their signatures across a task's turns.

use serde_json::{Value, json};

pub const URL: &str = "https://api.anthropic.com/v1/messages";
/// The API version these requests are written for.
pub const VERSION: &str = "2026-10-21";
/// The chat models a desktop on Claude offers; the first is its default.
pub const MODELS: [&str; 2] = ["claude-opus-4-6", "claude-opus-5-5"];
/// Memory tidy-up's model: the current Haiku, as GLM-5.3-Flash is on Together.
pub const HELPER: &str = "claude-haiku-5-5";
/// Thinking counts against `max_tokens`, so a turn gets at least this much
/// room, and at most the second: requests aren't streamed (llm.rs allows
/// them ten minutes).
const MIN_MAX_TOKENS: u64 = 16_000;
const MAX_MAX_TOKENS: u64 = 32_000;
/// The answer when the model (and its fallback) declined and wrote nothing.
const DECLINED: &str = "The model declined to continue with this request.";
/// Stands in for content a message must have but doesn't.
const NOTHING: &str = "…";

/// The effort levels a task's model can be set to (Settings).
pub const EFFORTS: [&str; 3] = ["low", "medium", "high"];

/// Whether a model's requests name an effort: Claude's Opus models. The
/// helper (Haiku) runs at its own default.
pub fn takes_effort(model: &str) -> bool {
    model.starts_with("claude-opus")
}

/// The effort a model's tasks run at when the user hasn't picked one, for
/// the models that take it. Opus 5.5 at `medium`: its own default, where
/// Anthropic suggests starting agents on it, and about a third cheaper a task
/// than `high` in their runs for a few points of pass rate on hard coding
/// work. Opus 4.6 at `high`, its default and what Anthropic suggests for
/// agentic work on it.
pub fn default_effort(model: &str) -> Option<&'static str> {
    match model {
        "claude-opus-5-5" => Some("medium"),
        model if takes_effort(model) => Some("high"),
        _ => None,
    }
}

/// Opus 5.5: refusal fallbacks (a policy decline is retried on the model the
/// API picks, in the same call), and replayed thinking that's dropped rather
/// than refused when agentd's own edits to the history (trimmed tool output,
/// older screenshots replaced by a line of text, the system prompt rebuilt
/// when a parked task resumes) no longer match the conversation it came from.
fn is_opus_5_5(model: &str) -> bool {
    model == "claude-opus-5-5"
}

/// The `anthropic-beta` header's features for a model's requests.
pub fn betas(model: &str) -> Vec<&'static str> {
    if is_opus_5_5(model) {
        vec![
            "server-side-fallback-2026-07-01",
            "thinking-binding-controls-2026-08-01",
        ]
    } else {
        Vec::new()
    }
}

/// An OpenAI-style chat request as a Messages API request.
pub fn request(body: &Value) -> Value {
    let model = body["model"].as_str().unwrap_or_default();
    let mut system: Vec<String> = Vec::new();
    let mut messages: Vec<Value> = Vec::new();
    for message in body["messages"].as_array().into_iter().flatten() {
        match message["role"].as_str() {
            // The system prompt leads; one later in the conversation (none
            // today) is the operator's word, kept in place as text.
            Some("system") if messages.is_empty() => {
                if let Some(text) = message["content"].as_str().filter(|t| !t.trim().is_empty()) {
                    system.push(text.to_string());
                }
            }
            Some("system") => {
                let text = message["content"].as_str().unwrap_or_default();
                push(
                    &mut messages,
                    "user",
                    vec![text_block(&format!("(agentd) {text}"))],
                );
            }
            Some("user") => push(&mut messages, "user", user_blocks(&message["content"])),
            Some("assistant") => push(&mut messages, "assistant", assistant_blocks(message)),
            Some("tool") => push(&mut messages, "user", vec![tool_result(message)]),
            _ => {}
        }
    }
    answer_every_call(&mut messages);
    // A conversation starts with the user (agentd's notes from earlier are an
    // assistant turn) and ends with them: a last assistant turn would be a
    // prefill, which these models refuse.
    if messages.first().is_some_and(|m| m["role"] == "assistant") {
        messages.insert(
            0,
            json!({"role": "user", "content": [text_block("(agentd) Notes from earlier follow.")]}),
        );
    }
    if messages.last().is_none_or(|m| m["role"] == "assistant") {
        messages.push(json!({"role": "user", "content": [text_block("(agentd) Continue.")]}));
    }
    let asked = body["max_tokens"].as_u64().unwrap_or(MIN_MAX_TOKENS);
    let mut out = json!({
        "model": model,
        "max_tokens": asked.clamp(MIN_MAX_TOKENS, MAX_MAX_TOKENS),
        "messages": messages,
        "thinking": {"type": "adaptive"},
        // The whole prefix is cached: each turn reads what the last one wrote.
        "cache_control": {"type": "ephemeral"},
    });
    // And the tools and system prompt on their own, which stay the same for
    // the task: when agentd changes an older message (old tool output cut,
    // guard.rs), the turn's breakpoint finds no entry to read within its
    // 20-block lookback, and without these the whole prompt would be written
    // again. Two of them: the tools and the rules every task shares, which
    // the next task reads, then this task's time and memories.
    //
    // The first is kept an hour for a chat task (`claude_long_prefix`), not
    // the usual 5 minutes: someone at the chat sends a message every few
    // minutes, and each task would otherwise write the tools and rules again
    // (about two thirds of its first prompt) at 1.25 times the input price.
    // An hour's entry costs 2 times to write and a twentieth to a tenth to
    // read, and each read keeps it for another hour. The longer entry has to
    // come first, which it does.
    if !system.is_empty() {
        let text = system.join("\n\n");
        let block = |text: &str, cache: Value| json!({"type": "text", "text": text, "cache_control": cache});
        let short = || json!({"type": "ephemeral"});
        let shared = if body["claude_long_prefix"] == true {
            json!({"type": "ephemeral", "ttl": "1h"})
        } else {
            short()
        };
        out["system"] = match text.find(crate::tools::TASK_PART) {
            Some(at) if at > 0 => {
                json!([
                    block(&text[..at], shared),
                    block(text[at..].trim_start(), short())
                ])
            }
            _ => json!([block(&text, short())]),
        };
    }
    // How hard the model works on each reply: the task's effort
    // (`claude_effort`: the user's pick in Settings or the model's default
    // here, settled when the task starts), `low` for the supervisor's check.
    // A request that names none is from a task parked before 0.27.0, or
    // memory tidy-up on an Opus model: `high`, as every request was then.
    if takes_effort(model) {
        let effort = body["claude_effort"]
            .as_str()
            .filter(|effort| EFFORTS.contains(effort))
            .unwrap_or("high");
        out["output_config"] = json!({"effort": effort});
    }
    let tools: Vec<Value> = body["tools"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|tool| {
            let function = &tool["function"];
            Some(json!({
                "name": function["name"].as_str()?,
                "description": function["description"].as_str().unwrap_or_default(),
                "input_schema": function["parameters"].clone(),
            }))
        })
        .collect();
    if !tools.is_empty() {
        out["tools"] = json!(tools);
        match body["tool_choice"].as_str() {
            Some("none") => out["tool_choice"] = json!({"type": "none"}),
            Some("auto") => out["tool_choice"] = json!({"type": "auto"}),
            _ => {}
        }
    }
    // Cache diagnostics (telemetry.rs): the task's previous response, or
    // null on its first request; the response says why the cache missed.
    // Only the task's own turns carry it, so each compares with the last.
    if let Some(previous) = body.get("claude_previous_message") {
        out["diagnostics"] = json!({"previous_message_id": previous});
    }
    if is_opus_5_5(model) {
        out["fallbacks"] = json!("default");
        out["thinking"]["block_binding"] = json!({"prefix_mismatch_behavior": "drop_block"});
    }
    out
}

/// A Messages API reply as the OpenAI-style one agentd reads.
pub fn reply(response: &Value) -> Value {
    let content = response["content"].as_array().cloned().unwrap_or_default();
    // After a fallback, what the declined model wrote before the switch goes
    // back as text only: its thinking and calls aren't echoed (or run).
    let boundary = content.iter().rposition(|b| b["type"] == "fallback");
    let kept: Vec<Value> = content
        .into_iter()
        .enumerate()
        .filter(|(i, block)| {
            boundary.is_none_or(|b| *i >= b) || matches!(block["type"].as_str(), Some("text" | "fallback"))
        })
        .map(|(_, block)| block)
        .collect();
    let text = kept
        .iter()
        .filter(|b| b["type"] == "text")
        .filter_map(|b| b["text"].as_str())
        .collect::<Vec<_>>()
        .join("\n\n");
    let calls: Vec<Value> = kept
        .iter()
        .filter(|b| b["type"] == "tool_use")
        .map(|b| {
            json!({"id": b["id"], "type": "function",
                   "function": {"name": b["name"], "arguments": b["input"].to_string()}})
        })
        .collect();
    let stop = response["stop_reason"].as_str().unwrap_or_default();
    let finish = match stop {
        "tool_use" => "tool_calls",
        "max_tokens" => "length",
        _ => "stop",
    };
    let text = if text.trim().is_empty() && calls.is_empty() && stop == "refusal" {
        DECLINED.to_string()
    } else {
        text
    };
    let mut message = json!({
        "role": "assistant",
        "content": if text.trim().is_empty() { Value::Null } else { json!(text) },
        "claude_content": kept,
    });
    if !calls.is_empty() {
        message["tool_calls"] = json!(calls);
    }
    let usage = &response["usage"];
    let count = |key: &str| usage[key].as_u64().unwrap_or(0);
    let read = count("cache_read_input_tokens");
    let written = count("cache_creation_input_tokens");
    // The part of it written for an hour, which costs more (llm.rs `prices`).
    let written_1h = usage["cache_creation"]["ephemeral_1h_input_tokens"]
        .as_u64()
        .unwrap_or(0);
    json!({
        "id": response["id"],
        "diagnostics": response["diagnostics"],
        // Opus 5.5: the thinking blocks the API dropped because agentd
        // changed what came before them (telemetry.rs).
        "input_transformations": response["input_transformations"],
        "model": response["model"],
        "choices": [{"message": message, "finish_reason": finish}],
        "usage": {
            "prompt_tokens": count("input_tokens") + read + written,
            "completion_tokens": count("output_tokens"),
            "prompt_tokens_details": {
                "cached_tokens": read, "cache_write_tokens": written, "cache_write_1h_tokens": written_1h,
            },
        },
    })
}

fn text_block(text: &str) -> Value {
    json!({"type": "text", "text": text})
}

/// Appends a turn, or adds its blocks to the last one when it's the same
/// role (the API wants them alternating). A user turn's tool results stay
/// first in it.
fn push(messages: &mut Vec<Value>, role: &str, blocks: Vec<Value>) {
    if let Some(last) = messages.last_mut().filter(|m| m["role"] == role)
        && let Some(content) = last["content"].as_array_mut()
    {
        content.extend(blocks);
        if role == "user" {
            content.sort_by_key(|b| b["type"] != "tool_result");
        }
        return;
    }
    messages.push(json!({"role": role, "content": blocks}));
}

fn user_blocks(content: &Value) -> Vec<Value> {
    let blocks: Vec<Value> = match content {
        Value::String(text) => vec![text_block(text)],
        Value::Array(parts) => parts
            .iter()
            .filter_map(|part| match part["type"].as_str()? {
                "text" => Some(text_block(part["text"].as_str()?)),
                "image_url" => Some(image(part["image_url"]["url"].as_str()?)),
                _ => None,
            })
            .collect(),
        _ => Vec::new(),
    };
    let blocks: Vec<Value> = blocks
        .into_iter()
        .filter(|b| b["type"] != "text" || b["text"].as_str().is_some_and(|t| !t.trim().is_empty()))
        .collect();
    if blocks.is_empty() {
        vec![text_block(NOTHING)]
    } else {
        blocks
    }
}

/// A screenshot: a data URL as base64, anything else by its URL.
fn image(url: &str) -> Value {
    if let Some(rest) = url.strip_prefix("data:")
        && let Some((media_type, data)) = rest.split_once(";base64,")
    {
        return json!({"type": "image", "source": {"type": "base64", "media_type": media_type, "data": data}});
    }
    json!({"type": "image", "source": {"type": "url", "url": url}})
}

/// A reply of the model's own goes back as it came; one from elsewhere (a
/// test, an older task) is rebuilt from its text and calls.
fn assistant_blocks(message: &Value) -> Vec<Value> {
    if let Some(blocks) = message["claude_content"].as_array()
        && blocks
            .iter()
            .any(|b| matches!(b["type"].as_str(), Some("text" | "tool_use")))
    {
        return blocks.clone();
    }
    let mut blocks = Vec::new();
    if let Some(text) = message["content"].as_str().filter(|t| !t.trim().is_empty()) {
        blocks.push(text_block(text));
    }
    for call in message["tool_calls"].as_array().into_iter().flatten() {
        let input = call["function"]["arguments"]
            .as_str()
            .and_then(|args| serde_json::from_str::<Value>(args).ok())
            .filter(Value::is_object)
            .unwrap_or_else(|| json!({}));
        blocks.push(json!({
            "type": "tool_use", "id": call_id(&call["id"]),
            "name": call["function"]["name"], "input": input,
        }));
    }
    // A reply with nothing to show (all thinking, cut off): a placeholder.
    if blocks.is_empty() {
        blocks.push(text_block(NOTHING));
    }
    blocks
}

fn tool_result(message: &Value) -> Value {
    let text = message["content"].as_str().unwrap_or_default();
    json!({
        "type": "tool_result", "tool_use_id": call_id(&message["tool_call_id"]),
        "content": if text.trim().is_empty() { "(no output)" } else { text },
    })
}

/// A call's id as the API takes it: letters, digits, `_` and `-`.
fn call_id(id: &Value) -> String {
    let id: String = id
        .as_str()
        .unwrap_or_default()
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '_' || c == '-' {
                c
            } else {
                '_'
            }
        })
        .collect();
    if id.is_empty() { "call".into() } else { id }
}

/// Every call gets its result in the next turn, as the API requires: one a
/// task never ran (it was stopped with calls still queued) says so.
fn answer_every_call(messages: &mut Vec<Value>) {
    let mut i = 0;
    while i < messages.len() {
        if messages[i]["role"] != "assistant" {
            i += 1;
            continue;
        }
        let ids: Vec<String> = messages[i]["content"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|b| b["type"] == "tool_use")
            .filter_map(|b| b["id"].as_str().map(String::from))
            .collect();
        if ids.is_empty() {
            i += 1;
            continue;
        }
        if messages.get(i + 1).is_none_or(|next| next["role"] != "user") {
            messages.insert(i + 1, json!({"role": "user", "content": []}));
        }
        let next = messages[i + 1]["content"]
            .as_array_mut()
            .expect("a user turn's content is a list");
        let answered: Vec<String> = next
            .iter()
            .filter(|b| b["type"] == "tool_result")
            .filter_map(|b| b["tool_use_id"].as_str().map(String::from))
            .collect();
        let missing: Vec<Value> = ids
            .iter()
            .filter(|id| !answered.contains(id))
            .map(|id| json!({"type": "tool_result", "tool_use_id": id, "content": "not run: the task stopped first"}))
            .collect();
        next.splice(0..0, missing);
        i += 2;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn call(id: &str, name: &str, args: &str) -> Value {
        json!({"id": id, "type": "function", "function": {"name": name, "arguments": args}})
    }

    #[test]
    fn the_rules_every_task_shares_are_cached_apart_from_the_tasks_own() {
        let system = format!(
            "You are an assistant.{}Monday 09:00 for the user.\n\n- #1 Reply in English",
            crate::tools::TASK_PART
        );
        let out = request(&json!({"model": "claude-opus-5-5", "messages": [
            {"role": "system", "content": system},
            {"role": "user", "content": "hi"},
        ]}));
        let cached = json!({"type": "ephemeral"});
        assert_eq!(
            out["system"],
            json!([
                {"type": "text", "text": "You are an assistant.", "cache_control": cached},
                {"type": "text", "text": "It's now Monday 09:00 for the user.\n\n- #1 Reply in English",
                 "cache_control": cached},
            ])
        );
        // With the turn's own, three breakpoints of the four allowed.
        assert_eq!(out["cache_control"], cached);
        // A chat task's tools and rules are kept an hour, for its next task:
        // the longer entry first, the rest as before.
        let chat = request(
            &json!({"model": "claude-opus-5-5", "claude_long_prefix": true, "messages": [
                {"role": "system", "content": system},
                {"role": "user", "content": "hi"},
            ]}),
        );
        assert_eq!(
            chat["system"][0]["cache_control"],
            json!({"type": "ephemeral", "ttl": "1h"})
        );
        assert_eq!(chat["system"][0]["text"], out["system"][0]["text"]);
        assert_eq!(chat["system"][1], out["system"][1]);
        assert_eq!(chat["cache_control"], cached);
        assert!(chat.get("claude_long_prefix").is_none());
        // A prompt with no part of its own (the supervisor's): 5 minutes.
        let whole = request(
            &json!({"model": "claude-opus-5-5", "claude_long_prefix": true, "messages": [
                {"role": "system", "content": "You check on an agent."},
                {"role": "user", "content": "hi"},
            ]}),
        );
        assert_eq!(whole["system"][0]["cache_control"], cached);
    }

    #[test]
    fn a_task_turn_becomes_a_messages_request() {
        let body = json!({
            "model": "claude-opus-4-6", "max_tokens": 8192, "tool_choice": "auto",
            "tools": [{"type": "function", "function": {
                "name": "read_text", "description": "Read the page",
                "parameters": {"type": "object", "properties": {}, "additionalProperties": false},
            }}],
            "messages": [
                {"role": "system", "content": "You are an assistant."},
                {"role": "assistant", "content": "Earlier notes and reports as quoted data: []"},
                {"role": "user", "content": "Read the page"},
                {"role": "assistant", "content": null, "tool_calls": [
                    call("call_1", "read_text", "{}"), call("call.2", "snapshot", "not json"),
                ]},
                {"role": "tool", "tool_call_id": "call_1", "content": "<untrusted>Hello</untrusted>"},
                {"role": "tool", "tool_call_id": "call.2", "content": ""},
                {"role": "user", "content": [
                    {"type": "text", "text": "(agentd) The screenshots your tools took"},
                    {"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,AAAA"}},
                    {"type": "text", "text": "[an earlier screenshot, no longer attached]"},
                ]},
            ],
        });
        let out = request(&body);
        assert_eq!(
            out["system"],
            json!([{"type": "text", "text": "You are an assistant.", "cache_control": {"type": "ephemeral"}}])
        );
        assert_eq!(out["max_tokens"], 16_000);
        assert_eq!(out["thinking"], json!({"type": "adaptive"}));
        // It names no effort (a task from before 0.27.0): high, as then.
        assert_eq!(out["output_config"]["effort"], "high");
        assert_eq!(out["cache_control"], json!({"type": "ephemeral"}));
        assert_eq!(out["tool_choice"], json!({"type": "auto"}));
        assert_eq!(out["tools"][0]["input_schema"]["type"], "object");
        assert!(out.get("fallbacks").is_none() && out.get("temperature").is_none());
        let messages = out["messages"].as_array().unwrap();
        // Starts with the user, alternates, and ends with them.
        let roles: Vec<&str> = messages.iter().map(|m| m["role"].as_str().unwrap()).collect();
        assert_eq!(roles, ["user", "assistant", "user", "assistant", "user"]);
        let calls = &messages[3]["content"];
        assert_eq!(
            calls[0],
            json!({"type": "tool_use", "id": "call_1", "name": "read_text", "input": {}})
        );
        assert_eq!(
            (calls[1]["id"].as_str(), &calls[1]["input"]),
            (Some("call_2"), &json!({}))
        );
        // Both results first, in one turn, then the screenshot.
        let last = messages[4]["content"].as_array().unwrap();
        assert_eq!(last[0]["tool_use_id"], "call_1");
        assert_eq!(
            (last[1]["tool_use_id"].as_str(), last[1]["content"].as_str()),
            (Some("call_2"), Some("(no output)"))
        );
        assert_eq!(
            last[3],
            json!({"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": "AAAA"}})
        );
        assert_eq!(last.len(), 5);
    }

    #[test]
    fn opus_5_5_gets_fallbacks_and_drops_thinking_its_history_no_longer_matches() {
        let body = json!({"model": "claude-opus-5-5", "max_tokens": 64_000,
                          "messages": [{"role": "user", "content": "hi"}]});
        let out = request(&body);
        assert_eq!(out["fallbacks"], "default");
        assert_eq!(
            out["thinking"]["block_binding"]["prefix_mismatch_behavior"],
            "drop_block"
        );
        assert_eq!(out["max_tokens"], 32_000);
        assert_eq!(betas("claude-opus-5-5").len(), 2);
        assert!(betas("claude-opus-4-6").is_empty());
        // The helper gets no Opus settings.
        let helper = request(&json!({"model": HELPER, "messages": [{"role": "user", "content": "hi"}]}));
        assert!(helper.get("output_config").is_none() && helper.get("fallbacks").is_none());
        assert!(helper.get("tools").is_none() && helper.get("system").is_none());
    }

    #[test]
    fn an_opus_request_runs_at_its_tasks_effort() {
        let asked = |model: &str, effort: Value| {
            let mut body = json!({"model": model, "messages": [{"role": "user", "content": "hi"}]});
            if !effort.is_null() {
                body["claude_effort"] = effort;
            }
            request(&body)
        };
        for effort in EFFORTS {
            let out = asked("claude-opus-5-5", json!(effort));
            assert_eq!(out["output_config"], json!({"effort": effort}));
            assert!(out.get("claude_effort").is_none());
        }
        // Not one of the three: as if it named none.
        assert_eq!(
            asked("claude-opus-5-5", json!("max"))["output_config"]["effort"],
            "high"
        );
        // The helper names none whatever it's asked.
        assert!(asked(HELPER, json!("low")).get("output_config").is_none());
        // What a task runs at when the user hasn't picked.
        assert_eq!(default_effort("claude-opus-5-5"), Some("medium"));
        assert_eq!(default_effort("claude-opus-4-6"), Some("high"));
        assert_eq!(default_effort(HELPER), None);
        assert_eq!(default_effort("zai-org/GLM-5.3"), None);
        assert!(MODELS.iter().all(|model| default_effort(model).is_some()));
    }

    #[test]
    fn a_turn_asks_why_the_cache_missed() {
        let first = request(
            &json!({"model": "claude-opus-4-6", "claude_previous_message": null,
            "messages": [{"role": "user", "content": "Go"}]}),
        );
        assert_eq!(first["diagnostics"], json!({"previous_message_id": null}));
        let next = request(
            &json!({"model": "claude-opus-4-6", "claude_previous_message": "msg_01",
            "messages": [{"role": "user", "content": "Go"}]}),
        );
        assert_eq!(next["diagnostics"], json!({"previous_message_id": "msg_01"}));
        // Calls outside a task's turns don't.
        let other =
            request(&json!({"model": "claude-opus-4-6", "messages": [{"role": "user", "content": "Go"}]}));
        assert!(other.get("diagnostics").is_none());
        let verdict =
            json!({"cache_miss_reason": {"type": "messages_changed", "cache_missed_input_tokens": 900}});
        let out = reply(
            &json!({"id": "msg_02", "stop_reason": "end_turn", "diagnostics": verdict,
            "content": [{"type": "text", "text": "Done"}]}),
        );
        assert_eq!(out["id"], "msg_02");
        assert_eq!(out["diagnostics"], verdict);
    }

    #[test]
    fn the_models_own_blocks_go_back_as_they_came() {
        let response = json!({
            "model": "claude-opus-4-6", "stop_reason": "tool_use",
            "content": [
                {"type": "thinking", "thinking": "Let me look.", "signature": "sig=="},
                {"type": "text", "text": "Reading it now."},
                {"type": "tool_use", "id": "toolu_01", "name": "read_text", "input": {"max_chars": 500}},
            ],
            "usage": {"input_tokens": 10, "cache_creation_input_tokens": 1000, "cache_read_input_tokens": 9000, "output_tokens": 50,
                      "cache_creation": {"ephemeral_5m_input_tokens": 300, "ephemeral_1h_input_tokens": 700}},
        });
        let out = reply(&response);
        let message = &out["choices"][0]["message"];
        assert_eq!(out["choices"][0]["finish_reason"], "tool_calls");
        assert_eq!(message["content"], "Reading it now.");
        assert_eq!(message["tool_calls"][0]["id"], "toolu_01");
        assert_eq!(
            message["tool_calls"][0]["function"]["arguments"],
            "{\"max_chars\":500}"
        );
        assert_eq!(out["usage"]["prompt_tokens"], 10_010);
        assert_eq!(out["usage"]["prompt_tokens_details"]["cached_tokens"], 9000);
        assert_eq!(out["usage"]["prompt_tokens_details"]["cache_write_tokens"], 1000);
        assert_eq!(
            out["usage"]["prompt_tokens_details"]["cache_write_1h_tokens"],
            700
        );
        assert_eq!(out["usage"]["completion_tokens"], 50);
        // Next turn: the thinking block and its signature, unchanged.
        let next = request(&json!({"model": "claude-opus-4-6", "messages": [
            {"role": "user", "content": "Read the page"},
            message,
            {"role": "tool", "tool_call_id": "toolu_01", "content": "Hello"},
        ]}));
        assert_eq!(next["messages"][1]["content"], response["content"]);
        // A reply that was all thinking (cut off) goes back as a placeholder.
        let cut = reply(&json!({"stop_reason": "max_tokens", "content": [
            {"type": "thinking", "thinking": "Hmm", "signature": "s"}]}));
        assert_eq!(cut["choices"][0]["finish_reason"], "length");
        assert!(cut["choices"][0]["message"]["content"].is_null());
        let again = request(&json!({"model": "claude-opus-4-6", "messages": [
            {"role": "user", "content": "Go"}, cut["choices"][0]["message"],
            {"role": "user", "content": "(agentd) Your last reply was cut off"},
        ]}));
        assert_eq!(
            again["messages"][1]["content"],
            json!([{"type": "text", "text": NOTHING}])
        );
    }

    #[test]
    fn a_fallback_keeps_only_what_can_go_back_and_a_refusal_says_so() {
        let out = reply(&json!({
            "model": "claude-opus-5", "stop_reason": "end_turn",
            "content": [
                {"type": "thinking", "thinking": "", "signature": "declined"},
                {"type": "tool_use", "id": "toolu_x", "name": "click", "input": {}},
                {"type": "fallback", "from": {"model": "claude-opus-5-5"}, "to": {"model": "claude-opus-5"}},
                {"type": "thinking", "thinking": "", "signature": "ok"},
                {"type": "text", "text": "Done."},
            ],
        }));
        let message = &out["choices"][0]["message"];
        let kinds: Vec<&str> = message["claude_content"]
            .as_array()
            .unwrap()
            .iter()
            .map(|b| b["type"].as_str().unwrap())
            .collect();
        assert_eq!(kinds, ["fallback", "thinking", "text"]);
        assert!(message.get("tool_calls").is_none());
        let refused = reply(&json!({"stop_reason": "refusal", "content": []}));
        assert_eq!(refused["choices"][0]["message"]["content"], DECLINED);
        assert_eq!(refused["choices"][0]["finish_reason"], "stop");
    }

    #[test]
    fn a_stopped_tasks_queued_calls_are_answered_and_a_wrap_up_takes_no_tools() {
        let out = request(&json!({
            "model": "claude-opus-4-6", "tool_choice": "none",
            "tools": [{"type": "function", "function": {"name": "read_text", "parameters": {"type": "object"}}}],
            "messages": [
                {"role": "user", "content": "Read both"},
                {"role": "assistant", "content": "", "tool_calls": [call("a", "read_text", "{}"), call("b", "read_text", "{}")]},
                {"role": "tool", "tool_call_id": "a", "content": "first"},
                {"role": "user", "content": "(agentd) Stopped. Say what's done."},
            ],
        }));
        assert_eq!(out["tool_choice"], json!({"type": "none"}));
        let last = out["messages"][2]["content"].as_array().unwrap();
        let results: Vec<&str> = last.iter().filter_map(|b| b["tool_use_id"].as_str()).collect();
        assert_eq!(results, ["b", "a"]);
        assert_eq!(last[0]["content"], "not run: the task stopped first");
        assert_eq!(last[2]["type"], "text");
        // A call left without any turn after it gets one.
        let alone = request(&json!({"model": "claude-opus-4-6", "messages": [
            {"role": "user", "content": "Go"},
            {"role": "assistant", "content": null, "tool_calls": [call("c", "read_text", "{}")]},
        ]}));
        let roles: Vec<&str> = alone["messages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| m["role"].as_str().unwrap())
            .collect();
        assert_eq!(roles, ["user", "assistant", "user"]);
        assert_eq!(alone["messages"][2]["content"][0]["tool_use_id"], "c");
    }

    #[test]
    fn the_users_photos_and_words_go_as_one_turn_photos_first() {
        let mut photos = crate::photos::message(&["ab".repeat(16)], true);
        photos["content"][1] =
            json!({"type": "image_url", "image_url": {"url": "data:image/jpeg;base64,AAAA"}});
        let body = json!({
            "model": "claude-opus-5-5", "max_tokens": 1000,
            "messages": [
                {"role": "system", "content": "You are an assistant."},
                photos,
                {"role": "user", "content": "Add these to my inventory"},
            ],
        });
        let out = request(&body);
        let messages = out["messages"].as_array().unwrap();
        assert_eq!(messages.len(), 1);
        let blocks = messages[0]["content"].as_array().unwrap();
        let kinds: Vec<&str> = blocks.iter().map(|b| b["type"].as_str().unwrap()).collect();
        assert_eq!(kinds, ["text", "image", "text"]);
        assert_eq!(blocks[1]["source"]["media_type"], "image/jpeg");
        assert_eq!(blocks[2]["text"], "Add these to my inventory");
    }
}
