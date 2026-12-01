//! Runs the agent's shell commands, each in its own transient systemd unit.
//!
//! Commands run as the shell user (`worker`): not agentd, so they can't read
//! agentd's secrets or state, and not the desktop user, so they can't reach
//! the browser, the screen or the Chrome profile. The root-owned launcher only
//! starts unprivileged commands with fixed isolation and resource limits.
//!
//! Each command has a `Route` to the internet: through Squid, or (one the
//! user approved) directly.
//!
//! The unit's hardening follows moltis' container settings (MIT License,
//! Copyright (c) the moltis contributors; crates/tools/src/sandbox/docker.rs):
//! no privilege escalation, no capabilities, a private /tmp, and limits on
//! memory, processes, CPU and run time. Stopping the unit kills everything the
//! command started.

use std::collections::{BTreeMap, VecDeque};
use std::path::PathBuf;
use std::process::{ExitStatus, Stdio};
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use serde_json::json;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};
use tokio::process::{Child, ChildStdin, Command};
use tokio::sync::watch;

#[derive(Clone)]
pub struct Shell {
    /// Empty: run as agentd's own user, directly (local development only).
    pub run_as: String,
    pub workdir: PathBuf,
    /// 0: worker, the main agent's shell user; N: agent slot N's
    /// (docs/project-agents.md), whose user and folders the helper knows.
    pub slot: usize,
}

pub const PRIVILEGED_HELPER: &str = "/usr/local/libexec/neo-agent-privileged";
const OUTPUT_HEAD: usize = 16 * 1024;
const OUTPUT_TAIL: usize = 8 * 1024;

/// The longest a command may run.
pub const MAX_COMMAND_SECS: u64 = 900;

/// How a shell user's command reaches the internet.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Route {
    /// Through Squid, the usual way.
    Proxy,
    /// An explicitly approved command using the direct egress slice.
    Direct,
}

/// What a command printed (stdout, then stderr) and how it ended.
pub struct ShellOutput {
    pub code: Option<i32>,
    pub timed_out: bool,
    /// The user pressed Stop while it ran.
    pub stopped: bool,
    pub text: String,
    /// Bytes of a long output that aren't in `text` (`Captured::cut`).
    omitted: usize,
    limit_secs: u64,
}

/// What the model gets of a long output: this much of its start…
const MODEL_HEAD_CHARS: usize = 3000;
/// …and this much of its end, where a build's error, a test's summary and
/// everything on stderr (which comes after stdout) are.
const MODEL_TAIL_CHARS: usize = 5000;

impl ShellOutput {
    /// For the model: the exit code, then the output, or the start and the
    /// end of a long one. Only the start (before 0.27.0) left the model
    /// running the command again through `tail` to see how it ended.
    pub fn for_model(&self) -> String {
        if self.stopped {
            return "stopped: the user stopped the task while this command ran".into();
        }
        if self.timed_out && self.text.is_empty() {
            return format!("error: timed out after {}s", self.limit_secs);
        }
        let code = self.code.map_or("?".to_string(), |c| c.to_string());
        let note = if self.timed_out { " (timed out)" } else { "" };
        let count = self.text.chars().count();
        if count <= MODEL_HEAD_CHARS + MODEL_TAIL_CHARS {
            return format!("exit code {code}{note}\n{}", self.text);
        }
        let start: String = self.text.chars().take(MODEL_HEAD_CHARS).collect();
        let end: String = self.text.chars().skip(count - MODEL_TAIL_CHARS).collect();
        // What `text` itself left out of a larger output is in the part
        // dropped here, with its own note: counted, or megabytes would read
        // as a few thousand characters.
        let left_out = count - MODEL_HEAD_CHARS - MODEL_TAIL_CHARS + self.omitted;
        let about = if self.omitted > 0 { "about " } else { "" };
        format!(
            "exit code {code}{note}\n{start}\n[… {about}{left_out} characters left out here; to see them, run it \
             again through grep, head or tail …]\n{end}"
        )
    }

    /// For the app: the end of the output, which usually matters most.
    pub fn tail(&self, max_chars: usize) -> String {
        let count = self.text.chars().count();
        if count <= max_chars {
            return self.text.clone();
        }
        let kept: String = self.text.chars().skip(count - max_chars).collect();
        format!("[{} earlier characters]\n{kept}", count - max_chars)
    }
}

fn quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', r"'\''"))
}

/// A saved key a command uses: exported as `name`, read from `path`.
pub struct KeyFile {
    pub name: String,
    pub path: PathBuf,
}

/// `sudo apt install jq` → (true, "apt install jq").
pub fn split_sudo(command: &str) -> (bool, &str) {
    match command.trim_start().strip_prefix("sudo ") {
        Some(rest) => (true, rest.trim_start()),
        None => (false, command),
    }
}

/// Captured beyond each cut: at least the longest saved value
/// (secrets::MAX_LEN), so a value that starts before a cut is whole in the
/// buffer, and is redacted, not split, when the output is cut to size.
const MARGIN: usize = crate::secrets::MAX_LEN;

/// One stream's output, bounded while the command runs.
#[derive(Default)]
struct Captured {
    /// The first OUTPUT_HEAD + MARGIN bytes.
    head: Vec<u8>,
    /// The last OUTPUT_TAIL + MARGIN bytes after those.
    tail: VecDeque<u8>,
    /// Bytes dropped between the two.
    omitted: usize,
}

impl Captured {
    fn push(&mut self, mut chunk: &[u8]) {
        let head_bytes = chunk.len().min(OUTPUT_HEAD + MARGIN - self.head.len());
        self.head.extend_from_slice(&chunk[..head_bytes]);
        chunk = &chunk[head_bytes..];
        let overflow = (self.tail.len() + chunk.len()).saturating_sub(OUTPUT_TAIL + MARGIN);
        self.omitted += overflow;
        let removed = overflow.min(self.tail.len());
        self.tail.drain(..removed);
        self.tail.extend(&chunk[overflow - removed..]);
    }

    #[cfg(test)]
    fn text(self, values: &[(String, String)]) -> String {
        self.cut(values).0
    }

    /// The output with `values` (name, value; longest first) redacted, cut to
    /// about OUTPUT_HEAD bytes from the start and OUTPUT_TAIL from the end,
    /// and how many bytes the cut left out. Values are found before cutting,
    /// and a cut inside one moves to its edge, so no part of a value is left
    /// at a cut. The margins make sure a value that runs past the captured
    /// bytes lies beyond the cuts.
    fn cut(mut self, values: &[(String, String)]) -> (String, usize) {
        if self.omitted == 0 {
            self.head.extend(self.tail);
            let all = String::from_utf8_lossy(&self.head);
            if all.len() <= OUTPUT_HEAD + OUTPUT_TAIL {
                return (redact(&all, values), 0);
            }
            let spans = spans(&all, values);
            let head_end = head_cut(&all, OUTPUT_HEAD, &spans);
            let tail_start = tail_cut(&all, all.len() - OUTPUT_TAIL, &spans).max(head_end);
            let omitted = tail_start - head_end;
            return (
                cut_text(&all[..head_end], omitted, &all[tail_start..], values),
                omitted,
            );
        }
        let head = String::from_utf8_lossy(&self.head);
        let tail = String::from_utf8_lossy(self.tail.make_contiguous());
        let head_end = head_cut(&head, OUTPUT_HEAD, &spans(&head, values));
        let tail_start = tail_cut(
            &tail,
            tail.len().saturating_sub(OUTPUT_TAIL),
            &spans(&tail, values),
        );
        let omitted = head.len() - head_end + self.omitted + tail_start;
        (
            cut_text(&head[..head_end], omitted, &tail[tail_start..], values),
            omitted,
        )
    }
}

/// Where `values` occur in `text`, as merged, sorted byte ranges.
fn spans(text: &str, values: &[(String, String)]) -> Vec<(usize, usize)> {
    let mut found: Vec<(usize, usize)> = values
        .iter()
        .filter(|(_, value)| !value.is_empty())
        .flat_map(|(_, value)| {
            text.match_indices(value.as_str())
                .map(|(start, value)| (start, start + value.len()))
        })
        .collect();
    found.sort_unstable();
    let mut merged: Vec<(usize, usize)> = Vec::with_capacity(found.len());
    for (start, end) in found {
        match merged.last_mut() {
            Some(last) if start < last.1 => last.1 = last.1.max(end),
            _ => merged.push((start, end)),
        }
    }
    merged
}

/// The end of the kept start: at most `at`, never inside a value.
fn head_cut(text: &str, at: usize, spans: &[(usize, usize)]) -> usize {
    let mut cut = at.min(text.len());
    while !text.is_char_boundary(cut) {
        cut -= 1;
    }
    for &(start, end) in spans {
        if start < cut && cut < end {
            cut = start;
        }
    }
    cut
}

/// The start of the kept end: at least `at`, never inside a value.
fn tail_cut(text: &str, at: usize, spans: &[(usize, usize)]) -> usize {
    let mut cut = at.min(text.len());
    while !text.is_char_boundary(cut) {
        cut += 1;
    }
    for &(start, end) in spans {
        if start < cut && cut < end {
            cut = end;
        }
    }
    cut
}

fn cut_text(head: &str, omitted: usize, tail: &str, values: &[(String, String)]) -> String {
    format!(
        "{}\n[{omitted} output bytes omitted]\n{}",
        redact(head, values),
        redact(tail, values)
    )
}

/// Each value (longest first) replaced by `[secret NAME]`.
fn redact(text: &str, values: &[(String, String)]) -> String {
    let mut text = text.to_string();
    for (name, value) in values {
        if !value.is_empty() && text.contains(value.as_str()) {
            text = text.replace(value.as_str(), &format!("[secret {name}]"));
        }
    }
    text
}

async fn capture(mut pipe: impl AsyncRead + Unpin) -> std::io::Result<Captured> {
    let mut captured = Captured::default();
    let mut chunk = [0; 8192];
    loop {
        let count = pipe.read(&mut chunk).await?;
        if count == 0 {
            return Ok(captured);
        }
        captured.push(&chunk[..count]);
    }
}

fn privileged(action: &str) -> Command {
    let mut process = Command::new("/usr/bin/sudo");
    process.args(["-n", "--", PRIVILEGED_HELPER, action]);
    process
}

async fn send_request(stdin: Option<ChildStdin>, request: &[u8]) -> std::io::Result<()> {
    if let Some(mut stdin) = stdin {
        stdin.write_all(request).await?;
    }
    Ok(())
}

async fn collect(mut child: Child, request: &[u8]) -> Result<(ExitStatus, Captured, Captured)> {
    let stdin = child.stdin.take();
    let stdout = child.stdout.take().context("capturing stdout")?;
    let stderr = child.stderr.take().context("capturing stderr")?;
    let (sent, status, stdout, stderr) = tokio::join!(
        send_request(stdin, request),
        child.wait(),
        capture(stdout),
        capture(stderr)
    );
    sent.context("sending the worker request")?;
    Ok((status?, stdout?, stderr?))
}

async fn stop_worker(unit: &str) -> Result<()> {
    let mut process = privileged("stop-worker");
    let mut child = process.stdin(Stdio::piped()).stdout(Stdio::null()).spawn()?;
    send_request(child.stdin.take(), unit.as_bytes()).await?;
    anyhow::ensure!(child.wait().await?.success(), "worker unit did not stop");
    Ok(())
}

impl Shell {
    /// Agent slot `slot`'s shell. In local development (no RUN_AS) its
    /// commands run in a folder of WORKDIR's of their own.
    pub fn for_slot(&self, slot: usize) -> Shell {
        let workdir = if self.run_as.is_empty() && slot > 0 {
            self.workdir.join(format!("agent-{slot}"))
        } else {
            self.workdir.clone()
        };
        Shell {
            run_as: self.run_as.clone(),
            workdir,
            slot,
        }
    }

    /// What the privileged helper's run-worker reads: a slot's command names
    /// its slot (worker's, slot 0, doesn't, as before agents).
    fn worker_request(
        &self,
        unit: &str,
        command: &str,
        timeout_secs: u64,
        route: Route,
        keys: &BTreeMap<&String, String>,
    ) -> serde_json::Value {
        let route = match route {
            Route::Proxy => "proxy",
            Route::Direct => "direct",
        };
        let mut request = json!({
            "unit": unit, "command": command, "seconds": timeout_secs, "route": route, "keys": keys,
        });
        if self.slot > 0 {
            request["slot"] = json!(self.slot);
        }
        request
    }

    /// `saved`: every saved key's (name, value), redacted from the output
    /// before it's cut to size, along with the values `keys` gave this command.
    pub async fn run(
        &self,
        command: &str,
        timeout_secs: u64,
        keys: &[KeyFile],
        saved: &[(String, String)],
        route: Route,
        cancel: &mut watch::Receiver<bool>,
    ) -> Result<ShellOutput> {
        let timeout_secs = timeout_secs.clamp(1, MAX_COMMAND_SECS);
        let unit = format!("agentd-cmd-{}", &uuid::Uuid::new_v4().simple().to_string()[..12]);
        let local = self.run_as.is_empty();
        let key_values = keys
            .iter()
            .map(|key| std::fs::read_to_string(&key.path).map(|value| (&key.name, value.trim().to_string())))
            .collect::<std::io::Result<BTreeMap<_, _>>>()?;
        let (mut process, request) = if local {
            std::fs::create_dir_all(&self.workdir).context("making the work folder")?;
            let mut process = Command::new("/bin/bash");
            process
                .args(["--noprofile", "--norc", "-c"])
                .arg(format!(
                    "cd {} && {command}",
                    quote(&self.workdir.to_string_lossy())
                ))
                .stdin(Stdio::null())
                .env_clear()
                .env("PATH", "/usr/local/bin:/usr/bin:/bin:/opt/homebrew/bin")
                .envs(&key_values);
            if let Ok(home) = std::env::var("HOME") {
                process.env("HOME", home);
            }
            (process, Vec::new())
        } else {
            let mut process = privileged("run-worker");
            process.stdin(Stdio::piped());
            let request =
                serde_json::to_vec(&self.worker_request(&unit, command, timeout_secs, route, &key_values))?;
            (process, request)
        };
        process
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        let started = Instant::now();
        let child = process.spawn()?;
        let limit = Duration::from_secs(timeout_secs + 15);
        let ended = tokio::select! {
            output = tokio::time::timeout(limit, collect(child, &request)) => output.ok(),
            _ = cancel.wait_for(|stopped| *stopped) => None,
        };
        let Some(output) = ended else {
            // Stop (or our backstop timeout): stop the entire unit tree.
            if !local {
                match tokio::time::timeout(Duration::from_secs(30), stop_worker(&unit)).await {
                    Ok(Ok(())) => {}
                    Ok(Err(err)) => tracing::error!(%err, %unit, "couldn't stop the worker command"),
                    Err(_) => tracing::error!(%unit, "timed out waiting for the worker to stop"),
                }
            }
            let stopped = *cancel.borrow();
            return Ok(ShellOutput {
                code: None,
                timed_out: !stopped,
                stopped,
                text: String::new(),
                omitted: 0,
                limit_secs: timeout_secs,
            });
        };
        let (status, stdout, stderr) = output?;
        // The values this command received (still redacted if a key was
        // rotated while it ran) and every saved one, longest first.
        let mut values: Vec<(String, String)> = key_values
            .iter()
            .map(|(name, value)| ((*name).clone(), value.clone()))
            .chain(saved.iter().cloned())
            .filter(|(_, value)| !value.is_empty())
            .collect();
        values.sort_by(|a, b| b.1.len().cmp(&a.1.len()).then_with(|| a.1.cmp(&b.1)));
        values.dedup_by(|a, b| a.1 == b.1);
        let (mut text, stdout_omitted) = stdout.cut(&values);
        let (stderr, stderr_omitted) = stderr.cut(&values);
        text.push_str(&stderr);
        let text = text.trim().to_string();
        Ok(ShellOutput {
            code: status.code(),
            timed_out: !local && started.elapsed() >= Duration::from_secs(timeout_secs),
            stopped: false,
            text,
            omitted: stdout_omitted + stderr_omitted,
            limit_secs: timeout_secs,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn shell(run_as: &str) -> Shell {
        Shell {
            run_as: run_as.into(),
            workdir: "/home/worker/work".into(),
            slot: 0,
        }
    }

    #[test]
    fn sudo_prefix() {
        assert_eq!(split_sudo("sudo apt install -y jq"), (true, "apt install -y jq"));
        assert_eq!(split_sudo("  sudo  ls"), (true, "ls"));
        assert_eq!(split_sudo("echo sudo"), (false, "echo sudo"));
    }

    #[tokio::test]
    async fn local_commands_get_keys_in_the_environment() {
        let dir = std::env::temp_dir().join(format!("agentd-key-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("API_KEY"), "abc123456789\n").unwrap();
        let shell = Shell {
            workdir: std::env::temp_dir(),
            ..shell("")
        };
        let keys = [KeyFile {
            name: "API_KEY".into(),
            path: dir.join("API_KEY"),
        }];
        let (_stop, mut cancel) = watch::channel(false);
        let out = shell
            .run("echo \"[$API_KEY]\"", 10, &keys, &[], Route::Proxy, &mut cancel)
            .await
            .unwrap();
        assert_eq!(out.text, "[[secret API_KEY]]");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn runs_locally_in_the_workdir() {
        let shell = Shell {
            workdir: std::env::temp_dir(),
            ..shell("")
        };
        let (_stop, mut cancel) = watch::channel(false);
        let out = shell
            .run("echo hi && pwd", 10, &[], &[], Route::Proxy, &mut cancel)
            .await
            .unwrap();
        assert!(
            out.for_model().starts_with("exit code 0\nhi"),
            "{}",
            out.for_model()
        );
        let out = shell
            .run("exit 3", 10, &[], &[], Route::Proxy, &mut cancel)
            .await
            .unwrap();
        assert_eq!(out.code, Some(3));
    }

    #[tokio::test]
    async fn an_agents_commands_run_as_its_slot_and_in_a_folder_of_their_own() {
        // On a desktop: the helper's request names the slot; worker's doesn't.
        let desktop = shell("worker");
        let key = "GITHUB_TOKEN".to_string();
        let keys = BTreeMap::from([(&key, "v".to_string())]);
        let main = desktop.worker_request("agentd-cmd-0123456789ab", "ls", 10, Route::Proxy, &keys);
        assert!(main.get("slot").is_none());
        let research =
            desktop
                .for_slot(2)
                .worker_request("agentd-cmd-0123456789ab", "ls", 10, Route::Proxy, &keys);
        assert_eq!(research["slot"], 2);
        assert_eq!(research["keys"]["GITHUB_TOKEN"], "v");
        assert_eq!(
            desktop.for_slot(2).workdir,
            desktop.workdir,
            "the helper picks the folder"
        );
        // In local development: a folder of WORKDIR's per slot.
        let dir = std::env::temp_dir().join(format!("agentd-slots-{}", uuid::Uuid::new_v4().simple()));
        let local = Shell {
            workdir: dir.clone(),
            ..shell("")
        };
        let (_stop, mut cancel) = watch::channel(false);
        let out = local
            .for_slot(1)
            .run("pwd", 10, &[], &[], Route::Proxy, &mut cancel)
            .await
            .unwrap();
        assert!(out.text.ends_with("agent-1"), "{}", out.text);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn stop_ends_a_running_command() {
        let shell = Shell {
            workdir: std::env::temp_dir(),
            ..shell("")
        };
        let (stop, mut cancel) = watch::channel(false);
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(200)).await;
            let _ = stop.send(true);
        });
        let started = Instant::now();
        let out = shell
            .run("sleep 30", 60, &[], &[], Route::Proxy, &mut cancel)
            .await
            .unwrap();
        assert!(out.stopped && started.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn tail_keeps_the_end() {
        let out = ShellOutput {
            code: Some(0),
            timed_out: false,
            stopped: false,
            text: "abcdef".into(),
            omitted: 0,
            limit_secs: 1,
        };
        assert_eq!(out.tail(10), "abcdef");
        assert_eq!(out.tail(2), "[4 earlier characters]\nef");
    }

    #[test]
    fn the_model_gets_the_start_and_the_end_of_a_long_output() {
        let output = |text: String| ShellOutput {
            code: Some(1),
            timed_out: false,
            stopped: false,
            text,
            omitted: 0,
            limit_secs: 1,
        };
        // A short one whole.
        assert_eq!(
            output("ok\nerror: nope".into()).for_model(),
            "exit code 1\nok\nerror: nope"
        );
        // A long build log: its first lines, and the error at its end.
        let log = format!(
            "Compiling…\n{}error[E0308]: mismatched types",
            "é noise\n".repeat(2000)
        );
        let seen = output(log.clone()).for_model();
        assert!(seen.starts_with("exit code 1\nCompiling…\n"), "{seen}");
        assert!(seen.ends_with("error[E0308]: mismatched types"), "{seen}");
        let left_out = log.chars().count() - MODEL_HEAD_CHARS - MODEL_TAIL_CHARS;
        assert!(
            seen.contains(&format!("[… {left_out} characters left out here")),
            "{seen}"
        );
        assert!(seen.chars().count() < MODEL_HEAD_CHARS + MODEL_TAIL_CHARS + 200);
        // Megabytes of it: what wasn't kept while it ran is counted too, since
        // the note that says so is in the part left out here.
        let mut build = Captured::default();
        let line = "warning: unused variable\n".as_bytes();
        (0..100_000).for_each(|_| build.push(line));
        let printed = 100_000 * line.len();
        let (text, omitted) = build.cut(&[]);
        let (head, tail) = text
            .split_once(&format!("\n[{omitted} output bytes omitted]\n"))
            .expect("the cut's own note");
        assert_eq!(head.len() + tail.len() + omitted, printed);
        let seen = ShellOutput {
            omitted,
            ..output(text.clone())
        }
        .for_model();
        assert!(!seen.contains("output bytes omitted"), "{seen}");
        let left_out = text.chars().count() - MODEL_HEAD_CHARS - MODEL_TAIL_CHARS + omitted;
        assert!(left_out > printed - 9000 && left_out < printed, "{left_out}");
        assert!(
            seen.contains(&format!("[… about {left_out} characters left out here")),
            "{seen}"
        );
    }

    /// Feeds `bytes` in pipe-sized chunks, as `capture` does.
    fn captured(bytes: &[u8]) -> Captured {
        let mut output = Captured::default();
        bytes.chunks(8192).for_each(|chunk| output.push(chunk));
        output
    }

    /// The kept start and end of a cut text (around the omitted marker).
    fn halves(text: &str) -> (&str, &str) {
        let (head, rest) = text.split_once("\n[").expect("an omitted marker");
        (head, rest.split_once("]\n").expect("the marker's end").1)
    }

    #[test]
    fn output_keeps_a_bounded_head_and_tail() {
        // Within the margins: one buffer, cut to size at the end.
        let output = captured(
            &[
                vec![b'a'; OUTPUT_HEAD],
                vec![b'b'; OUTPUT_TAIL + 101],
                b"END".to_vec(),
            ]
            .concat(),
        );
        assert_eq!(output.omitted, 0);
        let text = output.text(&[]);
        let (head, tail) = halves(&text);
        assert_eq!((head.len(), tail.len()), (OUTPUT_HEAD, OUTPUT_TAIL));
        assert!(head.starts_with('a') && tail.ends_with("END"));
        assert!(text.contains("[104 output bytes omitted]"));
        // Far past them: the buffers stay bounded while the command runs.
        let output = captured(&[vec![b'a'; 100_000], b"END".to_vec()].concat());
        assert_eq!(output.head.len(), OUTPUT_HEAD + MARGIN);
        assert_eq!(output.tail.len(), OUTPUT_TAIL + MARGIN);
        let text = output.text(&[]);
        let (head, tail) = halves(&text);
        assert_eq!((head.len(), tail.len()), (OUTPUT_HEAD, OUTPUT_TAIL));
        assert!(tail.ends_with("END"));
        let omitted = 100_003 - OUTPUT_HEAD - OUTPUT_TAIL;
        assert!(text.contains(&format!("[{omitted} output bytes omitted]")));
        // Short output is whole.
        assert_eq!(captured(b"hello").text(&[]), "hello");
    }

    #[test]
    fn no_part_of_a_saved_value_is_left_at_a_cut() {
        // Letters the filler and the markers never use.
        let short = "QZQQZZQZZQ_QQZQ".to_string();
        let longest = "Q".repeat(crate::secrets::MAX_LEN);
        for value in [short, longest] {
            let values = [("K".to_string(), value.clone())];
            let length = value.len();
            // (total output, where the value starts): straddling each cut and
            // each captured buffer's edge, with and without bytes dropped.
            let small = OUTPUT_HEAD + OUTPUT_TAIL + MARGIN;
            let large = 200_000;
            let cases = [
                (small, OUTPUT_HEAD - 5),
                (small, small - OUTPUT_TAIL - 5),
                (large, OUTPUT_HEAD - 5),
                (large, large - OUTPUT_TAIL - 5),
                (large, OUTPUT_HEAD + MARGIN - 5),
                (large, large - OUTPUT_TAIL - MARGIN - 5),
                (large, OUTPUT_HEAD - length),
                (large, large - OUTPUT_TAIL),
            ];
            for (total, at) in cases {
                let mut bytes = vec![b'a'; total];
                bytes[at..at + length].copy_from_slice(value.as_bytes());
                let text = captured(&bytes).text(&values);
                assert!(
                    !text.contains('Q') && !text.contains('Z'),
                    "{length}-byte value at {at} of {total}: a fragment is left"
                );
                assert!(text.contains("output bytes omitted"), "{total}");
            }
            // Wholly inside what's kept, it's redacted where it was.
            let mut bytes = vec![b'a'; 200_000];
            bytes[100..100 + length].copy_from_slice(value.as_bytes());
            let tail_at = bytes.len() - length;
            bytes[tail_at..].copy_from_slice(value.as_bytes());
            let text = captured(&bytes).text(&values);
            let (head, tail) = halves(&text);
            assert!(head.starts_with(&format!("{}[secret K]a", "a".repeat(100))));
            assert!(tail.ends_with("[secret K]"));
            assert!(!text.contains('Q'));
        }
    }

    #[tokio::test]
    async fn long_output_with_a_key_keeps_its_start_end_and_hints() {
        let dir = std::env::temp_dir().join(format!("agentd-key-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("API_KEY"), "abc123456789\n").unwrap();
        let shell = Shell {
            workdir: std::env::temp_dir(),
            ..shell("")
        };
        let keys = [KeyFile {
            name: "API_KEY".into(),
            path: dir.join("API_KEY"),
        }];
        let saved = [("OTHER_KEY".to_string(), "zyx987654321".to_string())];
        let (_stop, mut cancel) = watch::channel(false);
        let command = "echo \"start $API_KEY zyx987654321\"; head -c 100000 /dev/zero | tr '\\0' x; echo; \
                       echo \"$API_KEY\"; echo 'curl: (56) CONNECT tunnel failed, response 403'";
        let out = shell
            .run(command, 10, &keys, &saved, Route::Proxy, &mut cancel)
            .await
            .unwrap();
        assert!(
            out.text.starts_with("start [secret API_KEY] [secret OTHER_KEY]"),
            "{}",
            out.text.chars().take(80).collect::<String>()
        );
        assert!(out.text.contains("output bytes omitted"));
        assert!(!out.text.contains("abc123456789") && !out.text.contains("zyx987654321"));
        assert!(crate::access::refused_by_proxy(&out.text));
        std::fs::remove_dir_all(dir).unwrap();
    }
}
