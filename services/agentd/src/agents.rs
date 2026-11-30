//! Agents the user creates, one per project (docs/project-agents.md): each has
//! its own conversations, memory, schedules and saved keys, and a slot on the
//! desktop, which is its own Chrome (and, with the slot's shell user, its own
//! commands and files). The main agent is the desktop's own; it's a row too.
//!
//! Only a person creates, changes or deletes an agent, through the API: no
//! tool reaches any of this.

use std::collections::HashSet;
use std::sync::Arc;
use std::time::Duration;

use anyhow::Result;
use serde_json::{Value, json};

use crate::agent::Agent;
use crate::store::{AgentRow, MAIN};

/// The colours an agent can be (the apps draw them).
pub const COLORS: [&str; 12] = [
    "red", "orange", "amber", "yellow", "lime", "green", "teal", "cyan", "blue", "indigo", "purple", "pink",
];
const NAME_MAX_CHARS: usize = 40;
const PURPOSE_MAX_CHARS: usize = 200;
/// Sites in an allowance, at most.
const ALLOWANCE_MAX_SITES: usize = 20;
/// How long a slot's Chrome gets to answer on DevTools after it's started.
const BROWSER_UP_SECS: u64 = if cfg!(test) { 1 } else { 20 };

#[derive(Debug)]
pub enum AgentError {
    /// For the user: what's wrong with the request.
    Invalid(String),
    /// A name in use, no free slot, busy: the state, not the request.
    Conflict(String),
    NotFound,
    /// Its Chrome didn't start.
    Unavailable(String),
    Failed(anyhow::Error),
}

impl From<anyhow::Error> for AgentError {
    fn from(err: anyhow::Error) -> Self {
        AgentError::Failed(err)
    }
}

/// What the user changes about an agent (None: as it is).
#[derive(Default)]
pub struct AgentChange {
    pub name: Option<String>,
    pub color: Option<String>,
    pub purpose: Option<String>,
    pub allowance: Option<Value>,
}

/// A name: one line, 1 to 40 characters, trimmed.
fn check_name(name: &str) -> Result<String, AgentError> {
    let name = name.trim();
    if name.is_empty() || name.chars().count() > NAME_MAX_CHARS || name.chars().any(char::is_control) {
        return Err(AgentError::Invalid(format!(
            "a name is one line of 1 to {NAME_MAX_CHARS} characters"
        )));
    }
    Ok(name.to_string())
}

fn check_color(color: &str) -> Result<String, AgentError> {
    let color = color.trim().to_ascii_lowercase();
    if !COLORS.contains(&color.as_str()) {
        return Err(AgentError::Invalid(format!(
            "the colour is one of {}",
            COLORS.join(", ")
        )));
    }
    Ok(color)
}

fn check_purpose(purpose: &str) -> Result<String, AgentError> {
    let purpose = purpose.trim();
    if purpose.chars().count() > PURPOSE_MAX_CHARS || purpose.chars().any(char::is_control) {
        return Err(AgentError::Invalid(format!(
            "what it's for is one line, at most {PURPOSE_MAX_CHARS} characters"
        )));
    }
    Ok(purpose.to_string())
}

/// An allowance (§7.3): `{"sites": [host, ...]}`, each an exact public DNS
/// name, as a plan step's site is.
fn check_allowance(allowance: &Value) -> Result<Value, AgentError> {
    let Some(fields) = allowance.as_object() else {
        return Err(AgentError::Invalid("the allowance is {\"sites\": [...]}".into()));
    };
    if fields.keys().any(|key| key != "sites") {
        return Err(AgentError::Invalid("an allowance has sites only".into()));
    }
    let mut sites: Vec<String> = Vec::new();
    for site in fields
        .get("sites")
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or_default()
    {
        // As a plan step's site: an exact public DNS name.
        let host = match site
            .as_str()
            .map(|raw| crate::access::check_host(raw.trim().trim_end_matches('.')))
        {
            Some(Ok(host)) => host.to_ascii_lowercase(),
            Some(Err(problem)) => return Err(AgentError::Invalid(format!("{site}: {problem}"))),
            None => return Err(AgentError::Invalid(format!("not a site's name: {site}"))),
        };
        if !sites.contains(&host) {
            sites.push(host);
        }
    }
    if sites.len() > ALLOWANCE_MAX_SITES {
        return Err(AgentError::Invalid(format!(
            "an allowance has at most {ALLOWANCE_MAX_SITES} sites"
        )));
    }
    Ok(json!({"sites": sites}))
}

fn short_id() -> String {
    uuid::Uuid::new_v4().simple().to_string()[..12].to_string()
}

fn unix_now() -> i64 {
    crate::memory::unix_now()
}

impl Agent {
    /// The agents, the main agent first, and the slots: `{agents, slots:
    /// {total, free}}`. `browsers`: whether each one's Chrome answers (a
    /// DevTools call each, so only when asked: the apps' lists refresh often).
    pub async fn agents_view(&self, browsers: bool) -> Result<Value> {
        let rows = self.store.agents()?;
        let today = self.agents_today();
        let mut agents = Vec::new();
        for row in &rows {
            agents.push(self.describe_agent(row, &today, browsers).await);
        }
        let used = rows.iter().filter(|row| row.slot.is_some()).count();
        Ok(json!({
            "agents": agents,
            "slots": {"total": self.cfg.agent_slots, "free": self.cfg.agent_slots.saturating_sub(used)},
        }))
    }

    /// One agent (None: unknown or deleted).
    pub async fn agent_view(&self, id: &str) -> Option<Value> {
        let row = self.store.agent(id).ok().flatten()?;
        if row.deleted.is_some() {
            return None;
        }
        Some(self.describe_agent(&row, &self.agents_today(), true).await)
    }

    /// What each agent cost today.
    fn agents_today(&self) -> std::collections::HashMap<String, f64> {
        self.usage(1)
            .ok()
            .and_then(|usage| usage["by_agent"].as_array().cloned())
            .unwrap_or_default()
            .iter()
            .filter_map(|entry| Some((entry["id"].as_str()?.to_string(), entry["today"].as_f64()?)))
            .collect()
    }

    /// An agent as the apps see it: its fields, and its state over all its
    /// conversations (as a conversation's: working › waiting › paused ›
    /// queued › idle), what it needs from the user, its jobs from the main
    /// agent at work, its newest message, today's cost, and (`browser`, if
    /// asked) whether its Chrome answers: "up", "down", or null.
    async fn describe_agent(
        &self,
        row: &AgentRow,
        today: &std::collections::HashMap<String, f64>,
        probe: bool,
    ) -> Value {
        let sessions = self.sessions_view(&row.id, false).unwrap_or_default();
        let rank = |state: &str| match state {
            "working" => 4,
            "waiting" => 3,
            "paused" => 2,
            "queued" => 1,
            _ => 0,
        };
        let state = sessions
            .iter()
            .filter_map(|s| s["state"].as_str())
            .max_by_key(|state| rank(state))
            .unwrap_or("idle");
        let needs_you = sessions.iter().find_map(|s| s["needs_you"].as_str());
        let jobs = sessions
            .iter()
            .filter(|s| s["started_by"] == MAIN && s["state"] != "idle")
            .count();
        let last = sessions
            .iter()
            .filter_map(|s| s.get("last").filter(|last| !last.is_null()))
            .max_by_key(|last| last["ts"].as_i64().unwrap_or(0))
            .cloned();
        let browser = match row.slot {
            _ if !probe => None,
            None if row.id != MAIN => Some("down"),
            _ => Some(match self.cdp_for(&row.id) {
                Ok(cdp) if cdp.answers(Duration::from_millis(800)).await => "up",
                _ => "down",
            }),
        };
        json!({
            "id": row.id, "name": row.name, "color": row.color, "purpose": row.purpose,
            "created": row.created, "slot": row.slot, "home_session": row.home_session,
            "state": state, "needs_you": needs_you, "jobs": jobs, "last": last,
            "cost_today": today.get(&row.id).copied().unwrap_or(0.0),
            "allowance": row.allowance, "browser": browser,
        })
    }

    /// A new agent: the lowest free slot, its Chrome up, its home
    /// conversation. Nothing is kept if its Chrome doesn't start.
    pub async fn create_agent(
        self: &Arc<Self>,
        name: &str,
        color: &str,
        purpose: &str,
        by: Option<String>,
    ) -> Result<Value, AgentError> {
        let name = check_name(name)?;
        let color = check_color(color)?;
        let purpose = check_purpose(purpose)?;
        // One change to the agents at a time: two can't take the same slot.
        let _changing = self.agents_changing.lock().await;
        let rows = self.store.agents()?;
        if rows
            .iter()
            .any(|row| row.name.to_lowercase() == name.to_lowercase())
        {
            return Err(AgentError::Conflict(format!(
                "there's already an agent named {name}"
            )));
        }
        let used: HashSet<i64> = rows.iter().filter_map(|row| row.slot).collect();
        let Some(slot) = (1..=self.cfg.agent_slots as i64).find(|slot| !used.contains(slot)) else {
            return Err(AgentError::Conflict(match self.cfg.agent_slots {
                0 => "this desktop has no room for agents (AGENT_SLOTS is 0)".to_string(),
                total => format!("all {total} of this desktop's agent slots are in use: delete one first"),
            }));
        };
        self.slot_up(slot).await?;
        let id = short_id();
        let home = short_id();
        let row = match self
            .store
            .create_agent(&id, &name, &color, &purpose, slot, &home, unix_now())
        {
            Ok(row) => row,
            Err(err) => {
                // A Chrome started for nothing goes again.
                let _ = self.slot_down(slot).await;
                return Err(AgentError::Failed(err));
            }
        };
        tracing::info!(agent = %id, slot, by = ?by, "agent created");
        let view = self.describe_agent(&row, &Default::default(), true).await;
        let mut event = view.clone();
        event["agent"] = json!(id);
        event["by"] = json!(by);
        self.emit("agent.created", event);
        if let Some(session) = self.session_view(&home) {
            self.emit("session.created", session);
        }
        Ok(view)
    }

    /// Renames, recolours, rewrites what it's for, or sets the allowance.
    pub async fn update_agent(
        &self,
        id: &str,
        change: AgentChange,
        by: Option<String>,
    ) -> Result<Value, AgentError> {
        let row = match self.store.agent(id)? {
            Some(row) if row.deleted.is_none() => row,
            _ => return Err(AgentError::NotFound),
        };
        let name = change.name.as_deref().map(check_name).transpose()?;
        let color = change.color.as_deref().map(check_color).transpose()?;
        let purpose = change.purpose.as_deref().map(check_purpose).transpose()?;
        let allowance = change.allowance.as_ref().map(check_allowance).transpose()?;
        if id == MAIN && (name.is_some() || allowance.is_some()) {
            return Err(AgentError::Invalid(
                "the main agent keeps its name and needs no allowance".into(),
            ));
        }
        let _changing = self.agents_changing.lock().await;
        if let Some(name) = &name
            && self
                .store
                .agents()?
                .iter()
                .any(|other| other.id != id && other.name.to_lowercase() == name.to_lowercase())
        {
            return Err(AgentError::Conflict(format!(
                "there's already an agent named {name}"
            )));
        }
        let updated = self
            .store
            .update_agent(
                &row.id,
                name.as_deref(),
                color.as_deref(),
                purpose.as_deref(),
                allowance.as_ref(),
            )?
            .ok_or(AgentError::NotFound)?;
        tracing::info!(agent = %id, by = ?by, allowance = allowance.is_some(), "agent changed");
        let view = self.describe_agent(&updated, &self.agents_today(), true).await;
        let mut event = view.clone();
        event["agent"] = json!(id);
        event["by"] = json!(by);
        self.emit("agent.updated", event);
        Ok(view)
    }

    /// Deletes an agent and what's its (`confirm` is its name, typed by the
    /// user): refused while any of its conversations works or waits on a
    /// card, or one of its scheduled runs is in progress. Its slot is wiped
    /// (its Chrome's profile, its shell user's home) and free again.
    pub async fn delete_agent(&self, id: &str, confirm: &str, by: Option<String>) -> Result<(), AgentError> {
        if id == MAIN {
            return Err(AgentError::Conflict("the main agent can't be deleted".into()));
        }
        let row = match self.store.agent(id)? {
            Some(row) if row.deleted.is_none() => row,
            _ => return Err(AgentError::NotFound),
        };
        if confirm.trim().to_lowercase() != row.name.to_lowercase() {
            return Err(AgentError::Invalid("type the agent's name to delete it".into()));
        }
        let _changing = self.agents_changing.lock().await;
        let sessions: Vec<String> = self
            .store
            .sessions_of(id, false)?
            .into_iter()
            .chain(self.store.sessions_of(id, true)?)
            .map(|row| row.id)
            .collect();
        {
            let mut lanes = self.lanes.lock().unwrap();
            for session in &sessions {
                if lanes.get(session).is_some_and(|lane| lane.running.is_some())
                    || self.store.waiting_in(session)?
                {
                    return Err(AgentError::Conflict(
                        "one of its conversations is working or waiting on a card: stop it first".into(),
                    ));
                }
            }
            if self.background_agent().as_deref() == Some(id) {
                return Err(AgentError::Conflict(
                    "one of its scheduled tasks is running: wait for it, or pause the schedule".into(),
                ));
            }
            self.store.delete_agent(id, unix_now())?;
            for session in &sessions {
                lanes.remove(session);
            }
        }
        if let Err(err) = self.secrets.remove_agent(id) {
            tracing::error!(err = %format!("{err:#}"), agent = %id, "couldn't remove a deleted agent's keys");
        }
        if let Some(slot) = row.slot
            && let Err(err) = self.slot_wipe(slot).await
        {
            tracing::error!(err = %format!("{err:#?}"), agent = %id, slot, "couldn't wipe a deleted agent's slot");
        }
        self.schedules_changed.notify_one();
        tracing::info!(agent = %id, by = ?by, "agent deleted");
        self.emit("agent.deleted", json!({"agent": id, "id": id, "by": by}));
        for session in sessions {
            self.emit("session.deleted", json!({"id": session}));
        }
        Ok(())
    }

    /// Brings an agent's Chrome to the front of the screen (Open browser):
    /// its own conversation's tab.
    pub async fn browser_front(&self, id: &str) -> Result<(), AgentError> {
        match self.store.agent(id)? {
            Some(row) if row.deleted.is_none() => self.session_front(&row.home_session, None).await,
            _ => Err(AgentError::NotFound),
        }
    }

    /// Brings a conversation's window to the front of the screen, for Take
    /// over: its agent's Chrome (each agent has its own, so the one in front
    /// may be another's), at the tab an Action needed card of its kept
    /// (`action`), else the conversation's own window, else its agent's tab.
    pub async fn session_front(&self, session: &str, action: Option<&str>) -> Result<(), AgentError> {
        let row = match self.store.session(session)? {
            Some(row) if row.deleted.is_none() => row,
            _ => return Err(AgentError::NotFound),
        };
        let cdp = self.cdp_for(&row.agent)?;
        let pages = cdp
            .pages()
            .await
            .map_err(|err| AgentError::Unavailable(format!("its browser isn't answering: {err:#}")))?;
        let kept = action
            .and_then(|id| self.store.action(id).ok().flatten())
            .filter(|card| self.session_of(&card.run).as_deref() == Some(session))
            .and_then(|card| card.card["tab"].as_str().map(String::from));
        let own = if session == self.home_session(&row.agent) {
            self.store.setting(&crate::agent::tab_setting(&row.agent))?
        } else {
            row.tab_target.clone()
        };
        let target = [kept, own]
            .into_iter()
            .flatten()
            .find(|id| pages.iter().any(|page| &page.id == id))
            .or_else(|| pages.first().map(|page| page.id.clone()));
        match target {
            Some(target) => cdp.activate(&target).await.map_err(AgentError::Failed),
            None => {
                let page = cdp.new_page().await.map_err(AgentError::Failed)?;
                cdp.activate(&page.id).await.map_err(AgentError::Failed)
            }
        }
    }

    /// Every open card of every agent, newest first, for "Needs you".
    pub fn pending_view(&self) -> Result<Value> {
        let names: std::collections::HashMap<String, String> =
            self.store.agent_names()?.into_iter().collect();
        let cards: Vec<Value> = self
            .store
            .pending_list()?
            .into_iter()
            .map(|(pending, kind, session)| {
                let agent = self.session_agent(&session);
                let card = &pending.card;
                let summary = ["summary", "reason", "label", "name", "command"]
                    .iter()
                    .find_map(|key| card[*key].as_str().filter(|text| !text.trim().is_empty()))
                    .map(|text| self.secrets.redact(text).chars().take(200).collect::<String>());
                json!({
                    "id": pending.id, "kind": if kind == "action" { "action" } else { card["kind"].as_str().unwrap_or("shell") },
                    "task": pending.run, "session": session, "agent_name": names.get(&agent), "agent": agent,
                    "created": pending.created, "summary": summary,
                })
            })
            .collect();
        Ok(json!({"cards": cards}))
    }

    /// The agent whose task a parked card is (None: no such card).
    pub fn card_agent(&self, id: &str) -> Option<String> {
        let pending = self.store.parked(id).ok().flatten()?;
        Some(self.agent_of(&pending.run))
    }

    /// For `/status`: how many agents the user made, and how many of them
    /// work or wait on a card.
    pub fn agents_status(&self) -> Value {
        let agents = self.store.agents().unwrap_or_default();
        let working: HashSet<String> = self
            .working()
            .iter()
            .map(|(session, _)| self.session_agent(session))
            .collect();
        let waiting: HashSet<String> = self
            .store
            .waiting_sessions()
            .unwrap_or_default()
            .iter()
            .map(|session| self.session_agent(session))
            .collect();
        let made = |set: &HashSet<String>| set.iter().filter(|id| *id != MAIN).count();
        json!({
            "total": agents.iter().filter(|row| row.id != MAIN).count(),
            "working": made(&working),
            "waiting": made(&waiting),
            "slots": self.cfg.agent_slots,
        })
    }

    /// The agent of the scheduled run in progress, if any.
    fn background_agent(&self) -> Option<String> {
        let task = self.background_task()?;
        Some(self.agent_of(&task))
    }

    /// Brings a slot up: on the desktop, the privileged helper starts its
    /// Chrome (and makes its shell user's folders); then its DevTools must
    /// answer. In local development (RUN_AS empty) the slot's Chrome is the
    /// developer's (apps/web/dev/run.sh) and only has to answer.
    async fn slot_up(&self, slot: i64) -> Result<(), AgentError> {
        if !self.cfg.run_as.is_empty() {
            slot_helper("slot-up", slot)
                .await
                .map_err(|err| AgentError::Unavailable(format!("its browser didn't start: {err:#}")))?;
        }
        let url = usize::try_from(slot)
            .ok()
            .and_then(|slot| crate::config::slot_cdp_url(&self.cfg.cdp_url, slot))
            .ok_or_else(|| AgentError::Unavailable("CDP_URL has no port".into()))?;
        let cdp = crate::cdp::Cdp::new(&url)?;
        for _ in 0..BROWSER_UP_SECS * 2 {
            if cdp.answers(Duration::from_millis(400)).await {
                return Ok(());
            }
            tokio::time::sleep(Duration::from_millis(500)).await;
        }
        Err(AgentError::Unavailable(format!(
            "its browser didn't answer on {url} within {BROWSER_UP_SECS} seconds"
        )))
    }

    /// Stops a slot's Chrome (a creation that failed after it started).
    async fn slot_down(&self, slot: i64) -> Result<()> {
        if self.cfg.run_as.is_empty() {
            return Ok(());
        }
        slot_helper("slot-down", slot).await
    }

    /// Wipes a deleted agent's slot: the helper stops its Chrome, removes its
    /// profile and empties its shell user's home. In local development, its
    /// Chrome (the developer's) loses its cookies, other site data and tabs.
    async fn slot_wipe(&self, slot: i64) -> Result<()> {
        if !self.cfg.run_as.is_empty() {
            return slot_helper("slot-wipe", slot).await;
        }
        let url = usize::try_from(slot)
            .ok()
            .and_then(|slot| crate::config::slot_cdp_url(&self.cfg.cdp_url, slot))
            .ok_or_else(|| anyhow::anyhow!("CDP_URL has no port"))?;
        let cdp = crate::cdp::Cdp::new(&url)?;
        cdp.clear_browsing_data().await?;
        // And its tabs: a blank one first, so the Chrome stays open.
        let pages = cdp.pages().await?;
        cdp.new_page().await?;
        for page in pages {
            cdp.close(&page.id).await?;
        }
        Ok(())
    }
}

/// One of the privileged helper's slot operations, the slot on its stdin.
async fn slot_helper(operation: &str, slot: i64) -> Result<()> {
    use tokio::io::AsyncWriteExt;
    let mut child = tokio::process::Command::new("/usr/bin/sudo")
        .args(["-n", "--", crate::shell::PRIVILEGED_HELPER, operation])
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true)
        .spawn()?;
    if let Some(mut stdin) = child.stdin.take() {
        stdin.write_all(slot.to_string().as_bytes()).await?;
    }
    let output = tokio::time::timeout(Duration::from_secs(60), child.wait_with_output())
        .await
        .map_err(|_| anyhow::anyhow!("{operation} took over a minute"))??;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        anyhow::bail!("{operation} {slot} failed: {}", stderr.trim());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory;

    /// What the fake Chromes were asked to bring to the front: "<n>:<tab>",
    /// n being 0 for the main agent's Chrome and the slot for an agent's.
    type Activated = Arc<std::sync::Mutex<Vec<String>>>;

    /// Stand-ins for the desktop's Chromes: the main agent's on the base
    /// port (CDP_URL), each slot's on the base port + its number. Each lists
    /// two tabs ("tab-<n>-a", "tab-<n>-b"), records what it's asked to
    /// activate, and answers DevTools' `/json/version`.
    async fn fake_chromes(slots: u16) -> (String, Vec<tokio::task::JoinHandle<()>>, Activated) {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let activated: Activated = Default::default();
        'retry: for _ in 0..50 {
            let first = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let base = first.local_addr().unwrap().port();
            let mut listeners = vec![first];
            for slot in 1..=slots {
                match tokio::net::TcpListener::bind(("127.0.0.1", base + slot)).await {
                    Ok(listener) => listeners.push(listener),
                    Err(_) => continue 'retry,
                }
            }
            let servers = listeners
                .into_iter()
                .enumerate()
                .map(|(n, listener)| {
                    let activated = activated.clone();
                    tokio::spawn(async move {
                        while let Ok((mut stream, _)) = listener.accept().await {
                            let activated = activated.clone();
                            tokio::spawn(async move {
                                let mut request = [0u8; 2048];
                                let read = stream.read(&mut request).await.unwrap_or(0);
                                let text = String::from_utf8_lossy(&request[..read]).to_string();
                                let path = text.split_whitespace().nth(1).unwrap_or("/").to_string();
                                let body = if path == "/json/list" {
                                    format!(r#"[{{"id":"tab-{n}-a","type":"page","url":"about:blank"}},{{"id":"tab-{n}-b","type":"page","url":"about:blank"}}]"#)
                                } else if let Some(tab) = path.strip_prefix("/json/activate/") {
                                    activated.lock().unwrap().push(format!("{n}:{tab}"));
                                    "Target activated".to_string()
                                } else {
                                    r#"{"Browser":"FakeChrome/1"}"#.to_string()
                                };
                                let reply = format!(
                                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                                    body.len()
                                );
                                let _ = stream.write_all(reply.as_bytes()).await;
                            });
                        }
                    })
                })
                .collect();
            return (format!("http://127.0.0.1:{base}"), servers, activated);
        }
        panic!("no free ports for the fake Chromes");
    }

    /// A test agent whose CDP_URL has the main agent's Chrome and `slots`
    /// slots' Chromes answering.
    async fn with_slots(
        slots: u16,
    ) -> (
        Arc<Agent>,
        std::path::PathBuf,
        Vec<tokio::task::JoinHandle<()>>,
        Activated,
    ) {
        let (base, servers, activated) = fake_chromes(slots).await;
        let (agent, dir) = crate::agent::test_agent();
        let mut cfg = agent.cfg.clone();
        cfg.cdp_url = base;
        cfg.agent_slots = slots as usize;
        drop(agent);
        (Arc::new(Agent::new(cfg).unwrap()), dir, servers, activated)
    }

    #[tokio::test]
    async fn take_over_brings_the_conversations_own_chrome_and_tab_forward() {
        let (agent, dir, _servers, activated) = with_slots(1).await;
        let research = agent.create_agent("Research", "teal", "", None).await.unwrap();
        let (id, home) = (
            research["id"].as_str().unwrap(),
            research["home_session"].as_str().unwrap(),
        );
        let taken = || std::mem::take(&mut *activated.lock().unwrap());
        // The main agent's conversation: its Chrome (0), at the tab it works in.
        agent.store.set_setting("tab_target", "tab-0-b").unwrap();
        agent.session_front(MAIN, None).await.unwrap();
        assert_eq!(taken(), ["0:tab-0-b"]);
        // Research's own conversation: its Chrome (slot 1), at its tab.
        agent
            .store
            .set_setting(&crate::agent::tab_setting(id), "tab-1-b")
            .unwrap();
        agent.session_front(home, None).await.unwrap();
        assert_eq!(taken(), ["1:tab-1-b"]);
        // Open browser: the same.
        agent.browser_front(id).await.unwrap();
        assert_eq!(taken(), ["1:tab-1-b"]);
        // Another of its conversations: its own window; a tab that's gone, the first.
        let other = agent.create_session_in(id, None, None).unwrap();
        let other = other["id"].as_str().unwrap();
        agent.store.set_session_tab(other, Some("tab-1-a")).unwrap();
        agent.session_front(other, None).await.unwrap();
        agent.store.set_session_tab(other, Some("closed")).unwrap();
        agent.session_front(other, None).await.unwrap();
        assert_eq!(taken(), ["1:tab-1-a", "1:tab-1-a"]);
        assert!(matches!(
            agent.session_front("nope", None).await,
            Err(AgentError::NotFound)
        ));
        std::fs::remove_dir_all(dir).ok();
    }

    #[tokio::test]
    async fn an_agent_has_its_own_conversations_memory_schedules_keys_and_chrome() {
        let (agent, dir, _servers, _) = with_slots(2).await;
        let research = agent
            .create_agent(
                "Research",
                "Teal",
                "Acme's market research",
                Some("me@example.com".into()),
            )
            .await
            .unwrap();
        let id = research["id"].as_str().unwrap().to_string();
        let home = research["home_session"].as_str().unwrap().to_string();
        assert_eq!(
            (research["slot"].as_i64(), research["color"].as_str()),
            (Some(1), Some("teal"))
        );
        assert_eq!(research["browser"], "up");

        // Its Chrome is slot 1's: CDP_URL's port plus one.
        let base = reqwest::Url::parse(&agent.cfg.cdp_url).unwrap().port().unwrap();
        assert_eq!(agent.slot_cdps.len(), 2);
        assert!(agent.cdp_for(&id).is_ok() && agent.cdp_for("nobody").is_err());
        assert!(agent.cdp_for(&id).unwrap().answers(Duration::from_secs(2)).await);
        let _ = base;

        // A name in use, ignoring case, is refused.
        assert!(matches!(
            agent.create_agent("research", "red", "", None).await,
            Err(AgentError::Conflict(_))
        ));
        // Its conversations are its own: its home one, not the main agent's.
        let theirs: Vec<String> = agent
            .sessions_view(&id, false)
            .unwrap()
            .iter()
            .map(|s| s["id"].as_str().unwrap().to_string())
            .collect();
        assert_eq!(theirs, std::slice::from_ref(&home));
        assert!(
            agent
                .sessions_view(MAIN, false)
                .unwrap()
                .iter()
                .all(|s| s["agent"] == MAIN)
        );
        assert_eq!(agent.home_session(&id), home);
        assert_eq!(agent.session_agent(&home), id);
        assert!(matches!(
            agent.delete_session(&home),
            Err(crate::sessions::SessionError::Conflict(_))
        ));

        // Its memory: what it remembers, the main agent doesn't.
        let user = memory::Actor::User { login: None };
        let new = |text| memory::New {
            text,
            kind: "fact",
            replaces: None,
            valid_until: None,
        };
        memory::remember(
            &agent.store,
            &id,
            &agent.secrets,
            user,
            new("The Acme report is due Friday"),
        )
        .unwrap();
        memory::remember(
            &agent.store,
            MAIN,
            &agent.secrets,
            user,
            new("My dentist is on Tuesday"),
        )
        .unwrap();
        let theirs = memory::recall(&agent.store, &id, "Acme report dentist", None).unwrap();
        let mine = memory::recall(&agent.store, MAIN, "Acme report dentist", None).unwrap();
        assert!(theirs.hints.contains("Acme report") && !theirs.hints.contains("dentist"));
        assert!(mine.hints.contains("dentist") && !mine.hints.contains("Acme"));

        // Its schedules report to its home conversation.
        agent
            .add_user_schedule(
                &id,
                "Morning check",
                "Check the Acme inbox",
                "0 9 * * *",
                None,
                None,
                true,
            )
            .unwrap();
        let schedules = agent.store.schedules_of(&id).unwrap();
        assert_eq!(
            (schedules.len(), schedules[0].session.as_str()),
            (1, home.as_str())
        );
        assert!(agent.store.schedules_of(MAIN).unwrap().is_empty());

        // Its keys: the same name as the main agent's, a different value.
        agent
            .save_secret(&id, "GITHUB_TOKEN", "ghp_research_0123456789", None, None)
            .unwrap();
        agent
            .save_secret(MAIN, "GITHUB_TOKEN", "ghp_main_0123456789", None, None)
            .unwrap();
        assert_eq!(agent.secret_infos(&id).len(), 1);
        assert_eq!(agent.secret_infos(MAIN).len(), 1);
        assert!(dir.join("secrets").join(&id).join("GITHUB_TOKEN").is_file());

        // Events about its conversations name it; global ones the main agent.
        let seq = agent
            .emit(
                "message",
                json!({"role": "assistant", "text": "hi", "session": home}),
            )
            .unwrap();
        let event = agent.store.events_after(seq - 1, 1).unwrap().remove(0);
        assert_eq!(event.data["agent"], id.as_str());
        let seq = agent.emit("settings", json!({"x": 1})).unwrap();
        assert_eq!(
            agent.store.events_after(seq - 1, 1).unwrap()[0].data["agent"],
            MAIN
        );

        // The list: the main agent first, the slots left.
        let list = agent.agents_view(false).await.unwrap();
        assert!(list["agents"][1]["browser"].is_null(), "not asked");
        assert_eq!(
            agent.agents_view(true).await.unwrap()["agents"][1]["browser"],
            "up"
        );
        assert_eq!(list["agents"][0]["id"], MAIN);
        assert_eq!(list["agents"][1]["name"], "Research");
        assert_eq!(list["slots"], json!({"total": 2, "free": 1}));
        // Two slots: a second agent fits, a third doesn't.
        agent.create_agent("Books", "amber", "", None).await.unwrap();
        assert!(matches!(
            agent.create_agent("Travel", "blue", "", None).await,
            Err(AgentError::Conflict(_))
        ));

        // Renamed, recoloured, given sites it may act on.
        let changed = agent
            .update_agent(
                &id,
                AgentChange {
                    name: Some("Market research".into()),
                    allowance: Some(json!({"sites": ["mail.google.com"]})),
                    ..Default::default()
                },
                None,
            )
            .await
            .unwrap();
        assert_eq!(changed["name"], "Market research");
        assert_eq!(changed["allowance"], json!({"sites": ["mail.google.com"]}));
        assert!(matches!(
            agent
                .update_agent(
                    MAIN,
                    AgentChange {
                        name: Some("Boss".into()),
                        ..Default::default()
                    },
                    None
                )
                .await,
            Err(AgentError::Invalid(_))
        ));

        // Deleted with its name typed: everything of its goes, its slot is free.
        assert!(matches!(
            agent.delete_agent(&id, "Research", None).await,
            Err(AgentError::Invalid(_))
        ));
        assert!(matches!(
            agent.delete_agent(MAIN, "Main", None).await,
            Err(AgentError::Conflict(_))
        ));
        agent.delete_agent(&id, "market RESEARCH", None).await.unwrap();
        assert!(agent.agent_view(&id).await.is_none());
        assert!(agent.sessions_view(&id, false).unwrap().is_empty());
        assert!(agent.store.schedules_of(&id).unwrap().is_empty());
        assert!(agent.secret_infos(&id).is_empty());
        assert!(!dir.join("secrets").join(&id).exists());
        assert!(
            memory::recall(&agent.store, &id, "Acme report", None)
                .unwrap()
                .hints
                .is_empty()
        );
        assert_eq!(agent.secret_infos(MAIN).len(), 1, "the main agent's key stays");
        let travel = agent.create_agent("Travel", "blue", "", None).await.unwrap();
        assert_eq!(travel["slot"], 1, "the freed slot is taken again");
        std::fs::remove_dir_all(dir).ok();
    }

    #[tokio::test]
    async fn no_slots_no_agents_and_a_chrome_that_doesnt_answer_keeps_nothing() {
        let (agent, dir) = crate::agent::test_agent();
        assert!(matches!(
            agent.create_agent("Research", "teal", "", None).await,
            Err(AgentError::Conflict(_))
        ));
        drop(agent);
        // A slot whose Chrome never answers: refused, nothing kept.
        let (agent, _) = crate::agent::test_agent();
        let mut cfg = agent.cfg.clone();
        cfg.agent_slots = 1;
        cfg.cdp_url = "http://127.0.0.1:9".into();
        let agent = Arc::new(Agent::new(cfg).unwrap());
        let made = agent.create_agent("Research", "teal", "", None).await;
        assert!(matches!(made, Err(AgentError::Unavailable(_))), "{made:?}");
        assert_eq!(agent.store.agents().unwrap().len(), 1);
        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn names_colours_purposes_and_allowances_are_checked() {
        assert_eq!(check_name("  Research ").unwrap(), "Research");
        assert!(check_name("").is_err());
        assert!(check_name("two\nlines").is_err());
        assert!(check_name(&"x".repeat(41)).is_err());
        assert_eq!(check_color("Teal").unwrap(), "teal");
        assert!(check_color("chartreuse").is_err());
        assert!(check_purpose(&"x".repeat(201)).is_err());
        assert_eq!(check_purpose(" Acme's books ").unwrap(), "Acme's books");
        assert_eq!(
            check_allowance(&json!({"sites": ["Mail.Google.com.", "mail.google.com"]})).unwrap(),
            json!({"sites": ["mail.google.com"]})
        );
        assert!(check_allowance(&json!({"sites": ["localhost"]})).is_err());
        assert!(check_allowance(&json!({"sites": ["10.0.0.1"]})).is_err());
        assert!(check_allowance(&json!({"shell": true})).is_err(), "sites only");
    }
}
