//! Settings from KEY=VALUE files (AGENTD_CONFIG, AGENTD_SECRETS), then the environment.

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use secrecy::SecretString;

#[derive(Clone, Debug)]
pub struct Config {
    /// `unix:/run/agentd/agentd.sock` (production) or `127.0.0.1:8765` (local dev).
    pub listen: String,
    /// The deployment's provider (LLM_PROVIDER: anthropic or together; when
    /// unset, MODEL's, else the one it has a key for, else anthropic): its
    /// first model is the default, and LLM_URL is its endpoint. Tasks go to
    /// the provider of their model, whichever has a key (llm.rs).
    pub provider: crate::llm::Provider,
    /// The deployment's keys: ANTHROPIC_API_KEY and TOGETHER_API_KEY, and
    /// LLM_API_KEY for LLM_PROVIDER's. On a desktop they're in AGENTD_SECRETS
    /// (/etc/agentd/secrets.env, root:agentd 0640, written by Ansible from
    /// SSM or a home desktop's Keychain), which the shell user can't read. Optional: a key pasted in the
    /// app wins, and a desktop with none starts and asks for one. Never
    /// printed (Debug shows [REDACTED]).
    pub keys: Vec<(crate::llm::Provider, SecretString)>,
    /// The deployment provider's endpoint: Anthropic's Messages API, or an
    /// OpenAI-compatible chat completions URL (default Together's; the evals
    /// can use Bedrock's).
    pub llm_url: String,
    pub model: String,
    /// Memory tidy-up's model when the user hasn't picked one; empty: the
    /// helper of the chat model's provider.
    pub consolidation_model: String,
    pub cdp_url: String,
    /// How many agents the user can create beyond the main agent
    /// (docs/project-agents.md): slot N's Chrome listens on CDP_URL's port
    /// plus N, and its shell user is RUN_AS followed by N. 0: none.
    pub agent_slots: usize,
    pub state_dir: PathBuf,
    pub workdir: PathBuf,
    /// User that shell commands run as, in a hardened systemd unit. Not the
    /// desktop user: it can't reach the browser, the screen or the Chrome
    /// profile. Empty: run as agentd's own user (local development).
    pub run_as: String,
    /// The shell user's egress proxy, e.g. http://127.0.0.1:3128 (empty: none).
    pub shell_proxy: String,
    /// The file of sites the user allowed, which Squid reads (access.rs);
    /// empty: the agent can't ask for new sites on this desktop.
    pub egress_user_hosts: String,
    /// The deployment's list (Ansible's), as Squid has it: shown in Settings
    /// and checked before asking.
    pub egress_base_hosts: Vec<String>,
    pub policy_path: PathBuf,
    /// Skills: Markdown how-tos the agent reads on demand (skills.rs).
    pub skills_dir: PathBuf,
    /// The supervisor checks on a running task after this much working time
    /// (seconds) or this many model turns, whichever comes first (supervise.rs).
    /// There's no cap on steps: a task runs until it's done, is stopped, or the
    /// supervisor finds it stuck. 0 turns that trigger off.
    pub review_every_secs: u64,
    pub review_every_steps: u32,
    /// Notifications (notify.rs): the contact push services see in each
    /// request's VAPID token (a mailto: or https: URL).
    pub vapid_subject: String,
    /// Local development only: subscriptions may point at http://127.0.0.1.
    pub push_dev_endpoints: bool,
    /// Notifications to the iPhone and Mac apps (apns.rs): your Apple APNs auth
    /// key (a `.p8`, as PEM or that PEM base64-encoded) and the ids that name
    /// it. All three set turns the apps' notifications on; empty leaves them
    /// off (the apps still work, the browsers still get Web Push). Kept in
    /// /etc/agentd/secrets.env beside the model key.
    pub apns_auth_key: String,
    pub apns_key_id: String,
    pub apns_team_id: String,
    pub shell_tool: bool,
    pub desktop_name: String,
    /// Memory v2 (docs/memory-v2.md): kinds, trust, retrieval, consolidation.
    /// Off: the v1 memory path, on the v2 schema (which is always migrated).
    pub memory_v2: bool,
    /// How many conversations may work at the same moment (sessions.rs);
    /// more messages wait in the queue. At least 1.
    pub max_parallel_tasks: usize,
    /// Native apps on the desktop through the desktop broker and HCU
    /// (docs/desktop-apps.md): the app_* tools. Off unless the deployment
    /// opts in (DESKTOP_APPS=on).
    pub desktop_apps: bool,
    /// The broker's socket, which only agentd may open.
    pub desktop_broker: PathBuf,
    /// The apps the broker lets the agent use, by the names people know them
    /// by (DESKTOP_APP_NAMES, comma-separated; Ansible renders it from the
    /// broker's own list). The user lets an agent they made use some of them
    /// (docs/project-agents.md §7.5).
    pub desktop_app_names: Vec<String>,
    /// install_app: desktop apps from the Snap Store, each on a card the user
    /// approves, installed as root by the privileged helper (APP_INSTALLS=on).
    pub app_installs: bool,
    /// snapd's socket (local runs and tests can point elsewhere).
    pub snapd_socket: String,
    /// Checkpoints on long tasks (checkpoint.rs) until the user says in
    /// Settings: off unless the deployment turns them on (CHECKPOINTS=on).
    pub checkpoints: bool,
    /// A task's own work (everything after the request), in characters,
    /// from which a checkpoint may shorten it: at a finished plan step, or
    /// when the model saves notes by itself. Shorter work isn't worth what a
    /// checkpoint costs (the notes, and writing the rest to the cache again).
    pub checkpoint_min_chars: usize,
    /// …and from which agentd asks for notes whatever the plan says.
    pub checkpoint_force_chars: usize,
}

fn read_kv(path: &Path, into: &mut HashMap<String, String>) -> Result<()> {
    if !path.exists() {
        return Ok(());
    }
    let text = std::fs::read_to_string(path).with_context(|| format!("reading {}", path.display()))?;
    for line in text.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Some((key, value)) = line.split_once('=') {
            into.insert(key.trim().to_string(), value.trim().to_string());
        }
    }
    Ok(())
}

impl Config {
    pub fn load() -> Result<Self> {
        let env = |key: &str| std::env::var(key).ok().filter(|v| !v.is_empty());
        let mut kv = HashMap::new();
        read_kv(
            Path::new(&env("AGENTD_CONFIG").unwrap_or("/etc/agentd/agentd.env".into())),
            &mut kv,
        )?;
        read_kv(
            Path::new(&env("AGENTD_SECRETS").unwrap_or("/etc/agentd/secrets.env".into())),
            &mut kv,
        )?;
        // The environment wins, so local runs can override the files.
        let get = |key: &str, default: &str| -> String {
            env(key)
                .or_else(|| kv.get(key).cloned())
                .unwrap_or_else(|| default.to_string())
        };
        use crate::llm::Provider;
        let provider = match get("LLM_PROVIDER", "").as_str() {
            // MODEL's provider, else the one with a key; LLM_API_KEY alone was
            // always for an OpenAI-compatible endpoint (the evals, make
            // web-dev); else Claude.
            "" => Provider::of(&get("MODEL", ""))
                .or_else(|| {
                    Provider::ALL
                        .into_iter()
                        .find(|p| !get(p.key_name(), "").is_empty())
                })
                .or_else(|| (!get("LLM_API_KEY", "").is_empty()).then_some(Provider::Together))
                .unwrap_or(Provider::Anthropic),
            name => Provider::parse(name)
                .with_context(|| format!("LLM_PROVIDER is {name:?}: it's anthropic or together"))?,
        };
        let keys: Vec<(Provider, SecretString)> = Provider::ALL
            .into_iter()
            .filter_map(|p| {
                let key = Some(get("LLM_API_KEY", ""))
                    .filter(|k| p == provider && !k.is_empty())
                    .unwrap_or_else(|| get(p.key_name(), ""));
                (!key.is_empty()).then(|| (p, SecretString::from(key)))
            })
            .collect();
        Ok(Self {
            listen: get("LISTEN", "unix:/run/agentd/agentd.sock"),
            provider,
            keys,
            llm_url: get("LLM_URL", provider.default_url()),
            model: get("MODEL", provider.models()[0]),
            consolidation_model: get("CONSOLIDATION_MODEL", ""),
            cdp_url: get("CDP_URL", "http://127.0.0.1:9222"),
            agent_slots: get("AGENT_SLOTS", "0")
                .parse::<usize>()
                .context("AGENT_SLOTS")?
                .min(MAX_AGENT_SLOTS),
            state_dir: get("STATE_DIR", "/var/lib/agentd").into(),
            workdir: get("WORKDIR", "/home/worker/work").into(),
            run_as: std::env::var("RUN_AS").unwrap_or_else(|_| get("RUN_AS", "worker")),
            shell_proxy: get("SHELL_PROXY", ""),
            egress_user_hosts: get("EGRESS_USER_HOSTS", ""),
            egress_base_hosts: get("EGRESS_BASE_HOSTS", "")
                .split_whitespace()
                .map(str::to_ascii_lowercase)
                .collect(),
            policy_path: get("POLICY", "/etc/agentd/policy.toml").into(),
            skills_dir: get("SKILLS_DIR", "/etc/agentd/skills").into(),
            review_every_secs: get("REVIEW_EVERY_SECS", "1800")
                .parse()
                .context("REVIEW_EVERY_SECS")?,
            review_every_steps: get("REVIEW_EVERY_STEPS", "60")
                .parse()
                .context("REVIEW_EVERY_STEPS")?,
            vapid_subject: get("VAPID_SUBJECT", "mailto:neo-agent@example.com"),
            push_dev_endpoints: get("PUSH_DEV_ENDPOINTS", "off") == "on",
            apns_auth_key: get("APNS_AUTH_KEY", ""),
            apns_key_id: get("APNS_KEY_ID", ""),
            apns_team_id: get("APNS_TEAM_ID", ""),
            shell_tool: get("SHELL_TOOL", "on") == "on",
            desktop_name: get("DESKTOP_NAME", "neo-agent"),
            memory_v2: get("MEMORY_V2", "off") == "on",
            max_parallel_tasks: get("MAX_PARALLEL_TASKS", "3")
                .parse::<usize>()
                .context("MAX_PARALLEL_TASKS")?
                .max(1),
            desktop_apps: get("DESKTOP_APPS", "off") == "on",
            desktop_broker: get("DESKTOP_BROKER", "/run/neo-desktop/broker.sock").into(),
            desktop_app_names: get("DESKTOP_APP_NAMES", "")
                .split(',')
                .map(str::trim)
                .filter(|name| !name.is_empty())
                .map(String::from)
                .collect(),
            app_installs: get("APP_INSTALLS", "off") == "on",
            snapd_socket: get("SNAPD_SOCKET", crate::snaps::SNAPD_SOCKET),
            checkpoints: get("CHECKPOINTS", "off") == "on",
            checkpoint_min_chars: get("CHECKPOINT_MIN_CHARS", "60000")
                .parse()
                .context("CHECKPOINT_MIN_CHARS")?,
            checkpoint_force_chars: get("CHECKPOINT_FORCE_CHARS", "150000")
                .parse()
                .context("CHECKPOINT_FORCE_CHARS")?,
        })
    }
}

/// At most this many agents beside the main agent: each has a Chrome.
pub const MAX_AGENT_SLOTS: usize = 9;

/// Slot N's DevTools endpoint: `base`'s port plus N (`http://127.0.0.1:9222`
/// and slot 2: `http://127.0.0.1:9224`). None for a base without a port.
pub fn slot_cdp_url(base: &str, slot: usize) -> Option<String> {
    let mut url = reqwest::Url::parse(base).ok()?;
    let port = url
        .port_or_known_default()?
        .checked_add(u16::try_from(slot).ok()?)?;
    url.set_port(Some(port)).ok()?;
    Some(url.as_str().trim_end_matches('/').to_string())
}

#[cfg(test)]
mod slot_tests {
    #[test]
    fn a_slots_chrome_is_on_the_next_ports() {
        assert_eq!(
            super::slot_cdp_url("http://127.0.0.1:9222", 2).as_deref(),
            Some("http://127.0.0.1:9224")
        );
        assert_eq!(
            super::slot_cdp_url("http://127.0.0.1:9333/", 1).as_deref(),
            Some("http://127.0.0.1:9334")
        );
        assert_eq!(super::slot_cdp_url("not a url", 1), None);
    }
}
