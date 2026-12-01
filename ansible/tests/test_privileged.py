"""Exercise the root helper's input and state transitions without using sudo."""

import json
from pathlib import Path
import subprocess
import tempfile
import types
import unittest
from unittest.mock import patch

from jinja2 import Environment, StrictUndefined
import yaml


ROLE = Path(__file__).resolve().parents[1] / "roles" / "agentd"
UNIT = "agentd-cmd-123456789abc"


def helper(**overrides):
    defaults = yaml.safe_load((ROLE / "defaults" / "main.yml").read_text()) | overrides
    environment = Environment(undefined=StrictUndefined)
    environment.filters["to_json"] = json.dumps
    template = (ROLE / "templates" / "privileged.py.j2").read_text()
    module = types.ModuleType("privileged")
    exec(compile(environment.from_string(template).render(defaults), "privileged.py", "exec"), module.__dict__)
    return module


class PrivilegedHelperTests(unittest.TestCase):
    def setUp(self):
        self.helper = helper()
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name)

    def test_runner_arguments_keep_credentials_off_the_command_line(self):
        request = {
            "unit": UNIT, "command": "printf test", "seconds": 10, "route": "proxy",
            "keys": {"API_TOKEN": "mock-credential-value"},
        }
        self.helper.validate_run(request)
        args = self.helper.runner_args(request, self.path)
        self.assertIn("--uid=worker", args)
        self.assertIn("--property=BindsTo=neo-agent-guard.service agentd.service", args)
        self.assertIn("--setenv=PATH=/usr/sbin:/usr/bin:/sbin:/bin", args)
        self.assertEqual(args[-5:-1], ["/usr/bin/bash", "--noprofile", "--norc", "-c"])
        self.assertNotIn("mock-credential-value", " ".join(args))
        self.assertEqual((self.path / "API_TOKEN").read_text(), "mock-credential-value")
        self.assertEqual((self.path / "API_TOKEN").stat().st_mode & 0o777, 0o600)
        self.assertIn("--setenv=NO_PROXY=localhost,127.0.0.1,::1", args)
        self.assertIn("--setenv=no_proxy=localhost,127.0.0.1,::1", args)
        direct = self.helper.runner_args(dict(request, route="direct", keys={}), self.path)
        self.assertIn("--slice=neodirect.slice", direct)
        self.assertFalse(any(arg.startswith(("--setenv=NO_PROXY", "--setenv=HTTPS_PROXY")) for arg in direct))
        with self.assertRaises(ValueError):
            self.helper.validate_run(dict(request, route="direct"))
        with self.assertRaises(ValueError):
            self.helper.validate_run(dict(request, unit="squid"))

    def test_early_stop_cancels_a_pending_launch(self):
        self.helper.RUNTIME_DIR = self.path
        self.helper.WORKER_STATE = self.path / "worker"
        with patch.object(self.helper, "loaded", return_value=False):
            self.assertEqual(self.helper.stop_worker(UNIT), 0)
        self.assertTrue((self.helper.WORKER_STATE / UNIT).exists())
        request = {"unit": UNIT, "command": "printf hello", "seconds": 10, "route": "proxy", "keys": {}}
        with (
            patch.object(self.helper, "read_input", return_value=json.dumps(request)),
            patch.object(self.helper.pwd, "getpwnam", return_value=types.SimpleNamespace(pw_uid=1001)),
            patch.object(self.helper, "active", return_value=True),
            patch.object(self.helper.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)),
            patch.object(self.helper.subprocess, "Popen") as launch,
        ):
            self.assertEqual(self.helper.run_worker(), 1)
            launch.assert_not_called()

    def test_proxy_restarts_only_when_applied_policy_needs_reconciliation(self):
        self.helper.ALLOWED_HOSTS = self.path / "hosts"
        self.helper.APPLIED = self.path / "applied"
        commands = []

        def systemctl(*args):
            commands.append(args)
            code = int(args[0] == "start" and not self.helper.ALLOWED_HOSTS.is_file())
            return subprocess.CompletedProcess(args, code)

        with (
            patch.object(self.helper, "read_input", return_value="api.example.com"),
            patch.object(self.helper, "systemctl", side_effect=systemctl),
            patch.object(self.helper, "write_hosts", side_effect=self.helper.ALLOWED_HOSTS.write_text),
            patch.object(self.helper, "PROXY_LOCK", self.path / "proxy.lock"),
        ):
            self.assertEqual(self.helper.apply_proxy(), 0)
            self.assertEqual(commands[:2], [("stop", "squid.service"), ("start", "squid.service")])
            commands.clear()
            self.assertEqual(self.helper.apply_proxy(), 0)
            self.assertEqual(commands, [("is-active", "--quiet", "squid.service")])
            self.helper.APPLIED.unlink()
            commands.clear()
            self.assertEqual(self.helper.apply_proxy(), 0)
            self.assertEqual(commands[:2], [("stop", "squid.service"), ("start", "squid.service")])


if __name__ == "__main__":
    unittest.main()


class InstallSnapTests(unittest.TestCase):
    """install-snap: a strictly confined app from a verified publisher, the
    one the user approved, and its launchers placed as the desktop user."""

    def setUp(self):
        self.helper = helper()
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.launchers = Path(self.directory.name)
        self.helper.SNAP_LAUNCHERS = self.launchers
        self.publisher = "GKq9csPRQp1E5kUglZG9QTqDEBLrcszO"

    def store(self, **overrides):
        snap = {"name": "slack", "type": "app", "confinement": "strict", "version": "4.53.292",
                "publisher": {"id": self.publisher, "validation": "verified"}}
        snap.update(overrides)
        return snap

    def test_only_strict_apps_from_verified_publishers(self):
        cases = [
            (self.store(), True),
            (self.store(confinement="classic"), False),
            (self.store(confinement="devmode"), False),
            (self.store(type="os"), False),
            (self.store(publisher={"id": self.publisher, "validation": "unproven"}), False),
            (self.store(name="slack-unofficial"), False),
        ]
        for snap, allowed in cases:
            with patch.object(self.helper, "snapd_get", return_value=(200, {"result": [snap]})):
                if allowed:
                    self.assertEqual(self.helper.store_snap("slack")["version"], "4.53.292")
                else:
                    with self.assertRaises(ValueError, msg=str(snap)):
                        self.helper.store_snap("slack")

    def test_requests_are_checked_before_anything_runs(self):
        good = {"name": "slack", "publisher": self.publisher}
        self.assertEqual(self.helper.validate_install(good), ("slack", self.publisher))
        for bad in [
            dict(good, name="Slack"), dict(good, name="-slack"), dict(good, name="slack--x"),
            dict(good, name="123"), dict(good, name="a" * 41), dict(good, name="slack; rm -rf /"),
            dict(good, publisher="x"), dict(good, extra=1), {"name": "slack"}, ["slack"],
        ]:
            with self.assertRaises(ValueError, msg=str(bad)):
                self.helper.validate_install(bad)

    def test_installs_the_approved_publishers_snap_and_places_its_launchers(self):
        (self.launchers / "slack_slack.desktop").write_text("[Desktop Entry]\nName=Slack\n")
        (self.launchers / "slack_helper.desktop").write_text("[Desktop Entry]\nNoDisplay=true\n")
        (self.launchers / "slackware_x.desktop").write_text("[Desktop Entry]\nName=Other\n")
        calls = []

        def run(args, **kwargs):
            calls.append(args)
            return subprocess.CompletedProcess(args, 0)

        def snapd(path):
            if path.startswith("/v2/find"):
                return 200, {"result": [self.store()]}
            return 200, {"result": {"version": "4.53.292"}}

        request = json.dumps({"name": "slack", "publisher": self.publisher}).encode()
        stdin = types.SimpleNamespace(buffer=types.SimpleNamespace(read=lambda limit: request))
        out = []
        with patch.object(self.helper, "snapd_get", side_effect=snapd), \
                patch.object(self.helper.subprocess, "run", side_effect=run), \
                patch.object(self.helper.sys, "stdin", stdin), \
                patch.object(self.helper.pwd, "getpwnam", return_value=types.SimpleNamespace(pw_dir="/home/agent")), \
                patch("builtins.print", side_effect=lambda text: out.append(text)):
            self.assertEqual(self.helper.install_snap(), 0)
        self.assertEqual(calls[0], ["/usr/bin/snap", "install", "slack"])
        # Launchers go on the desktop as the desktop user, never as root, in a
        # unit of their own (agentd's sandbox hides /home from this helper).
        self.assertTrue(all(call[0] == "/usr/bin/systemd-run" and "--uid=agent" in call for call in calls[1:]), calls)
        self.assertEqual(calls[-1][-2:], ["/usr/bin/update-desktop-database", "/home/agent/.local/share/applications"])
        installed = [call[-1] for call in calls if "/usr/bin/install" in call]
        self.assertEqual(
            installed,
            ["/home/agent/Desktop/slack_slack.desktop", "/home/agent/.local/share/applications/slack_slack.desktop"],
        )
        self.assertEqual(json.loads(out[0]), {"name": "slack", "version": "4.53.292", "launchers": ["slack_slack.desktop"]})

    def test_another_publishers_snap_is_refused(self):
        request = json.dumps({"name": "slack", "publisher": "A" * 32}).encode()
        stdin = types.SimpleNamespace(buffer=types.SimpleNamespace(read=lambda limit: request))
        with patch.object(self.helper, "snapd_get", return_value=(200, {"result": [self.store()]})), \
                patch.object(self.helper.subprocess, "run") as run, \
                patch.object(self.helper.sys, "stdin", stdin):
            with self.assertRaises(ValueError):
                self.helper.install_snap()
        run.assert_not_called()


class AgentSlotTests(unittest.TestCase):
    """Agents the user makes (docs/project-agents.md): a command names its
    slot by number only, and the helper's own table gives the user and
    folders; slot-up, slot-down and slot-wipe take a slot number on stdin."""

    def setUp(self):
        self.helper = helper(agentd_agent_slots=3)
        self.request = {"unit": UNIT, "command": "uv run x.py", "seconds": 10, "route": "proxy", "keys": {}}

    def test_no_slots_by_default(self):
        plain = helper()
        self.assertEqual(plain.SLOTS, {})
        plain.validate_run(self.request)
        plain.validate_run(dict(self.request, slot=0))
        with self.assertRaises(ValueError):
            plain.validate_run(dict(self.request, slot=1))

    def test_a_slot_command_runs_as_its_user_in_its_folder(self):
        self.assertEqual(self.helper.SLOTS, {1: "worker1", 2: "worker2", 3: "worker3"})
        request = dict(self.request, slot=2)
        self.helper.validate_run(request)
        args = self.helper.runner_args(request, Path("/nonexistent"))
        self.assertIn("--uid=worker2", args)
        self.assertNotIn("--uid=worker", args)
        self.assertIn("--setenv=HOME=/home/worker2", args)
        self.assertTrue(args[-1].startswith("cd -- /home/worker2/work || exit\n"), args[-1])
        # worker's Nix tools, read-only, then its own; never worker's home.
        self.assertIn("--property=BindReadOnlyPaths=-/home/worker/.nix-profile:/opt/neo-worker-tools", args)
        self.assertIn(
            "--setenv=PATH=/opt/neo-worker-tools/bin:/home/worker2/.local/bin:/home/worker2/.npm-global/bin:"
            "/usr/sbin:/usr/bin:/sbin:/bin",
            args,
        )
        self.assertIn("--property=BindsTo=neo-agent-guard.service agentd.service", args)
        # With a saved key: the system's tools only, and no home, as worker's.
        keyed = self.helper.runner_args(dict(request, keys={"API_TOKEN": "x"}), Path(tempfile.mkdtemp()))
        self.assertIn("--setenv=PATH=/usr/sbin:/usr/bin:/sbin:/bin", keyed)
        self.assertIn("--setenv=HOME=/tmp", keyed)
        self.assertFalse(any("BindReadOnlyPaths" in arg for arg in keyed))
        # worker's own commands are as they were.
        plain = self.helper.runner_args(self.request, Path("/nonexistent"))
        self.assertIn("--uid=worker", plain)
        self.assertFalse(any("BindReadOnlyPaths" in arg for arg in plain))

    def test_slots_are_checked(self):
        for bad in (4, -1, True, "1", 1.0, None):
            with self.assertRaises(ValueError, msg=repr(bad)):
                self.helper.validate_run(dict(self.request, slot=bad))
        with self.assertRaises(ValueError):
            self.helper.validate_run(dict(self.request, slot=1, user="root"))
        for text in (b"0", b"4", b"12", b"x", b"../1", b""):
            stdin = types.SimpleNamespace(buffer=types.SimpleNamespace(read=lambda limit, text=text: text))
            with patch.object(self.helper.sys, "stdin", stdin), self.assertRaises(ValueError, msg=text):
                self.helper.read_slot()

    def run_operation(self, operation, slot=b"2\n"):
        calls = []

        def run(args, **kwargs):
            calls.append(args)
            # pkill: nothing ran as the user.
            return subprocess.CompletedProcess(args, 1 if "/usr/bin/pkill" in args else 0)

        stdin = types.SimpleNamespace(buffer=types.SimpleNamespace(read=lambda limit: slot))
        user = types.SimpleNamespace(pw_uid=1003)
        with patch.object(self.helper.subprocess, "run", side_effect=run), \
                patch.object(self.helper.sys, "stdin", stdin), \
                patch.object(self.helper.sys, "argv", ["neo-agent-privileged", operation]), \
                patch.object(self.helper.os, "geteuid", return_value=0), \
                patch.object(self.helper.pwd, "getpwnam", return_value=user):
            code = self.helper.main()
        return code, calls

    def test_slot_up_makes_its_folders_and_starts_its_chrome(self):
        code, calls = self.run_operation("slot-up")
        self.assertEqual(code, 0)
        made = [call[-1] for call in calls if "/usr/bin/install" in call]
        self.assertEqual(made, ["/home/worker2", "/home/worker2/work"])
        self.assertTrue(all(call[0] == "/usr/bin/systemd-run" for call in calls[:2]))
        self.assertEqual(calls[-1], ["/usr/bin/systemctl", "enable", "--now", "neo-chrome@2.service"])

    def test_slot_wipe_stops_its_chrome_first_then_removes_its_profile_and_home(self):
        code, calls = self.run_operation("slot-wipe")
        self.assertEqual(code, 0)
        self.assertEqual(calls[0], ["/usr/bin/systemctl", "disable", "--now", "neo-chrome@2.service"])
        self.assertEqual(calls[1][-4:], ["/usr/bin/pkill", "-KILL", "-u", "worker2"])
        self.assertEqual(
            calls[2][-6:],
            ["/usr/bin/rm", "-rf", "--one-file-system", "--", "/home/agent/chrome-profiles/2", "/home/worker2"],
        )
        # Its home again, empty, for the next agent in the slot.
        self.assertEqual([call[-1] for call in calls[3:]], ["/home/worker2", "/home/worker2/work"])

    def test_slot_down_and_a_bad_slot(self):
        code, calls = self.run_operation("slot-down")
        self.assertEqual((code, calls), (0, [["/usr/bin/systemctl", "disable", "--now", "neo-chrome@2.service"]]))
        # Nothing runs for a slot this desktop doesn't have.
        with self.assertRaises(ValueError):
            self.run_operation("slot-wipe", slot=b"7")


class ResetReadsTheSlotsTests(unittest.TestCase):
    """scripts/agentd-reset.py finds the agents' slots in the helper as
    rendered: their users, and where their Chrome profiles are."""

    def reset_function(self, name, helper_path):
        import ast

        script = (ROLE.parents[2] / "scripts" / "agentd-reset.py").read_text()
        remote = next(
            node.value.value for node in ast.parse(script).body
            if isinstance(node, ast.Assign) and getattr(node.targets[0], "id", "") == "REMOTE"
        )
        function = next(node for node in ast.parse(remote).body if isinstance(node, ast.FunctionDef) and node.name == name)
        namespace = {"HELPER": str(helper_path), "re": __import__("re")}
        exec(compile(ast.Module(body=[function], type_ignores=[]), "agentd-reset", "exec"), namespace)
        return namespace[name]

    def render(self, **overrides):
        defaults = yaml.safe_load((ROLE / "defaults" / "main.yml").read_text()) | overrides
        environment = Environment(undefined=StrictUndefined)
        environment.filters["to_json"] = json.dumps
        text = environment.from_string((ROLE / "templates" / "privileged.py.j2").read_text()).render(defaults)
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        path = Path(directory.name) / "neo-agent-privileged"
        path.write_text(text)
        return path

    def test_the_slots_and_their_profiles(self):
        path = self.render(agentd_agent_slots=3, agentd_desktop_home="/home/admin")
        slots, profiles = self.reset_function("helper_slots", path)()
        self.assertEqual(slots, {1: "worker1", 2: "worker2", 3: "worker3"})
        self.assertEqual(profiles, "/home/admin/chrome-profiles")

    def test_none_without_slots_or_a_helper(self):
        slots, _ = self.reset_function("helper_slots", self.render(agentd_agent_slots=0))()
        self.assertEqual(slots, {})
        self.assertEqual(self.reset_function("helper_slots", Path("/nonexistent"))(), ({}, None))


class SudoersTests(unittest.TestCase):
    """The sudoers file as Ansible renders it (trim_blocks on): install-snap
    only when installs are on, and every rule on its own line."""

    def render(self, installs, slots=0):
        defaults = yaml.safe_load((ROLE / "defaults" / "main.yml").read_text()) | {"agentd_agent_slots": slots}
        environment = Environment(undefined=StrictUndefined, trim_blocks=True)
        environment.filters["bool"] = lambda value: value is True or str(value).lower() in ("true", "yes", "on", "1")
        template = environment.from_string((ROLE / "templates" / "sudoers.j2").read_text())
        return template.render(defaults, ansible_managed="Ansible managed", agentd_app_installs=installs)

    def test_install_snap_only_when_installs_are_on(self):
        for installs in (True, False):
            lines = [line for line in self.render(installs).splitlines() if line and not line.startswith("#")]
            self.assertEqual(len(lines), 2, lines)
            self.assertTrue(lines[0].startswith("Cmnd_Alias NEO_AGENT_HELPER = "))
            self.assertEqual(lines[1], "agentd ALL=(root) NOPASSWD: NEO_AGENT_HELPER")
            self.assertEqual(lines[0].endswith("neo-agent-privileged install-snap"), installs)

    def test_slot_operations_only_with_agent_slots(self):
        self.assertNotIn("slot-", self.render(False))
        rule = self.render(False, slots=5).splitlines()
        alias = next(line for line in rule if line.startswith("Cmnd_Alias"))
        for operation in ("slot-up", "slot-down", "slot-wipe"):
            self.assertIn(f"/usr/local/libexec/neo-agent-privileged {operation}", alias)
        self.assertEqual(len([line for line in rule if line and not line.startswith("#")]), 2)
