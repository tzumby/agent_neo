"""A home desktop: the firewall rules as Ansible renders them for it and for
the EC2 desktop, the Keychain secrets, and make home-usb's installer."""

import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from jinja2 import Environment, StrictUndefined
import yaml


ANSIBLE = Path(__file__).resolve().parents[1]
ROOT = ANSIBLE.parent
SCRIPTS = ROOT / "scripts"


def render(path: Path, **variables) -> str:
    # As Ansible's template module does: trim_blocks on.
    environment = Environment(undefined=StrictUndefined, trim_blocks=True)
    environment.filters["bool"] = bool
    environment.filters["int"] = int
    return environment.from_string(path.read_text()).render(ansible_managed="managed", **variables)


def load(path: Path, name: str):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class TaskFileTests(unittest.TestCase):
    def test_no_task_uses_ansible_managed(self):
        # Ansible defines it for the template module only: in a copy task's
        # content it fails the play (agent slots' drop-ins, 2026-11-30).
        for path in sorted(ANSIBLE.glob("roles/*/tasks/*.yml")) + sorted(ANSIBLE.glob("roles/*/handlers/*.yml")) \
                + sorted(ANSIBLE.glob("playbooks/*.yml")):
            self.assertNotIn("ansible_managed", path.read_text(), path.relative_to(ANSIBLE))


class FirewallTests(unittest.TestCase):
    GUARD = ANSIBLE / "roles" / "agentd" / "templates" / "guard.nft.j2"
    BROWSER = ANSIBLE / "roles" / "desktop" / "templates" / "browser-guard.nft.j2"
    GUARD_VARS = {"agentd_proxy_uid": 13, "agentd_shell_uid": 1001, "agentd_egress_proxy_port": 3128}
    BROWSER_VARS = {"desktop_user_info": {"uid": 1002}}

    def test_ec2_desktop_keeps_global_ipv6(self):
        for template, variables in ((self.GUARD, self.GUARD_VARS), (self.BROWSER, self.BROWSER_VARS)):
            for flag in ({}, {"neo_block_ipv6_egress": False}):
                rules = render(template, **variables, **flag)
                self.assertIn("    ip6 daddr != 2000::/3 counter reject\n", rules)
                self.assertNotIn("nfproto", rules)
                self.assertNotIn("{%", rules)

    def test_home_desktop_gets_no_ipv6(self):
        for template, variables in ((self.GUARD, self.GUARD_VARS), (self.BROWSER, self.BROWSER_VARS)):
            rules = render(template, **variables, neo_block_ipv6_egress=True)
            self.assertIn("    meta nfproto ipv6 counter reject\n", rules)
            self.assertNotIn("2000::/3", rules)
            # Still inside public_only, after the private IPv4 ranges.
            chain = rules.split("chain public_only {", 1)[1].split("}\n", 1)[0]
            self.assertIn("meta nfproto ipv6 counter reject", chain)
            self.assertLess(chain.index("192.168.0.0/16"), chain.index("nfproto"))

    def test_every_shell_user_reaches_only_the_proxy(self):
        # No agent slots: worker's uid alone, as before.
        alone = render(self.GUARD, **self.GUARD_VARS)
        self.assertIn("    meta skuid 1001 counter reject\n", alone)
        self.assertNotIn("skuid {", alone)
        self.assertEqual(alone, render(self.GUARD, **self.GUARD_VARS, agentd_slot_uids=[]))
        # With slots (docs/project-agents.md): every rule that names worker
        # names each slot's user too.
        rules = render(self.GUARD, **self.GUARD_VARS, agentd_slot_uids=[1003, 1004])
        shell_rules = [line for line in rules.splitlines() if "skuid 1001" in line or "skuid {" in line]
        self.assertEqual(len(shell_rules), 6)
        for line in shell_rules:
            self.assertIn("meta skuid { 1001, 1003, 1004 } ", line)
        self.assertIn("    meta skuid { 1001, 1003, 1004 } counter reject\n", rules)
        if shutil.which("nft"):
            with tempfile.NamedTemporaryFile("w", suffix=".nft") as f:
                f.write(rules.replace('socket cgroupv2 level 1 "neodirect.slice" ', ""))
                f.flush()
                subprocess.run(["nft", "-c", "-f", f.name], check=True)

    def test_home_inbound_rules(self):
        template = ANSIBLE / "roles" / "home" / "templates" / "home-input.nft.j2"
        defaults = yaml.safe_load((ANSIBLE / "roles" / "home" / "defaults" / "main.yml").read_text())
        sources = {key: defaults[key] for key in ("home_ssh_sources_v4", "home_ssh_sources_v6")}
        rules = render(template, home_tailnet_port=41641, **sources)
        self.assertIn("policy drop;", rules)
        self.assertIn("ip saddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } tcp dport 22 accept", rules)
        self.assertIn("ip6 saddr { fe80::/10, fc00::/7 } tcp dport 22 accept", rules)
        self.assertIn("udp dport 41641 accept", rules)
        self.assertNotIn("udp dport 0", render(template, home_tailnet_port=0, **sources))
        if shutil.which("nft"):
            with tempfile.NamedTemporaryFile("w", suffix=".nft") as f:
                f.write(rules)
                f.flush()
                subprocess.run(["nft", "-c", "-f", f.name], check=True)

    def test_tailnet_proxy_port_only_when_set(self):
        template = ANSIBLE / "roles" / "tailnet_proxy" / "templates" / "tailnet-proxy.service.j2"
        variables = {
            "tailnet_proxy_hostname": "neo-agent-home", "tailnet_proxy_novnc": "http://127.0.0.1:6080",
            "tailnet_proxy_agentd_socket": "/run/agentd/agentd.sock", "tailnet_proxy_vnc": "127.0.0.1:5900",
            "web_app_dir": "/srv/web", "tailnet_proxy_allow": "",
        }
        environment = Environment(undefined=StrictUndefined, trim_blocks=True)
        environment.filters["int"] = int
        source = template.read_text()
        self.assertNotIn("-port", environment.from_string(source).render(ansible_managed="m", tailnet_proxy_port=0, **variables))
        unit = environment.from_string(source).render(ansible_managed="m", tailnet_proxy_port=41641, **variables)
        self.assertIn("-web /srv/web -port 41641\n", unit)


@unittest.skipUnless(sys.platform == "darwin" and Path("/usr/bin/security").exists(), "the Keychain is macOS's")
class KeychainTests(unittest.TestCase):
    """keychain_store.py writes, the neo_secret lookup reads, in a keychain of
    the test's own (never your login keychain)."""

    def setUp(self):
        directory = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, directory, True)
        self.keychain = os.path.join(directory, "test.keychain-db")
        subprocess.run(["/usr/bin/security", "create-keychain", "-p", "test", self.keychain], check=True)
        self.addCleanup(subprocess.run, ["/usr/bin/security", "delete-keychain", self.keychain], capture_output=True)
        subprocess.run(["/usr/bin/security", "unlock-keychain", "-p", "test", self.keychain], check=True)
        environment = patch.dict(os.environ, {"NEO_AGENT_KEYCHAIN": self.keychain})
        environment.start()
        self.addCleanup(environment.stop)
        sys.path.insert(0, str(SCRIPTS))
        self.addCleanup(sys.path.remove, str(SCRIPTS))
        self.store = load(SCRIPTS / "keychain_store.py", "keychain_store")
        self.lookup = load(ANSIBLE / "lookup_plugins" / "neo_secret.py", "neo_secret")

    def test_round_trip_and_replace(self):
        name = "/neo-agent/test/apns"
        value = '{"auth_key": "LS0t+/=", "q": "it\'s \\"quoted\\" and spaced"}'
        self.store.store(name, value)
        self.assertEqual(self.lookup.keychain_read(name, "error"), value)
        self.store.store(name, "second")
        self.assertEqual(self.lookup.keychain_read(name, "error"), "second")

    def test_missing(self):
        from ansible.errors import AnsibleError

        self.assertEqual(self.lookup.keychain_read("/neo-agent/test/missing", "skip"), "")
        with self.assertRaisesRegex(AnsibleError, "isn't in this Mac's Keychain"):
            self.lookup.keychain_read("/neo-agent/test/missing", "error")

    def test_names_are_checked(self):
        with self.assertRaises(SystemExit):
            self.store.store("not a name", "x")


class SecretLookupTests(unittest.TestCase):
    def test_ssm_backend_is_amazon_aws_lookup(self):
        from ansible.plugins import loader

        # Through Ansible's loader, which registers the plugin's options.
        loader.lookup_loader.add_directory(str(ANSIBLE / "lookup_plugins"))
        plugin = loader.lookup_loader.get("neo_secret")
        lookup = sys.modules[type(plugin).__module__]
        calls = []

        class Ssm:
            def run(self, terms, variables, **options):
                calls.append((terms, options))
                return ["from-ssm"]

        with patch.object(lookup.lookup_loader, "get", return_value=Ssm()):
            result = plugin.run(["/neo-agent/personal/llm/x"], {}, backend="ssm", region="us-east-2", on_missing="skip")
        self.assertEqual(result, ["from-ssm"])
        self.assertEqual(calls, [(["/neo-agent/personal/llm/x"], {"on_missing": "skip", "region": "us-east-2"})])


GRUB = """set timeout=30

loadfont unicode

set menu_color_normal=white/black
menuentry "Try or Install Ubuntu Server" {
\tset gfxpayload=keep
\tlinux\t/casper/vmlinuz  ---
\tinitrd\t/casper/initrd
}
menuentry "Ubuntu Server with the HWE kernel" {
\tlinux\t/casper/hwe-vmlinuz  ---
\tinitrd\t/casper/hwe-initrd
}
menuentry 'UEFI Firmware Settings' {
\tfwsetup
}
"""


class InstallerTests(unittest.TestCase):
    def setUp(self):
        sys.path.insert(0, str(SCRIPTS))
        self.addCleanup(sys.path.remove, str(SCRIPTS))
        self.box = load(SCRIPTS / "home-box.py", "home_box")

    def test_grub_boots_straight_into_the_install(self):
        patched = self.box.patch_grub(GRUB)
        self.assertIn("set timeout=5\n", patched)
        self.assertIn("\tlinux\t/casper/vmlinuz  autoinstall ---\n", patched)
        self.assertIn("\tlinux\t/casper/hwe-vmlinuz  autoinstall ---\n", patched)
        self.assertEqual(patched.count("autoinstall"), 2)
        self.assertEqual(self.box.patch_grub(patched), patched)
        with self.assertRaises(SystemExit):
            self.box.patch_grub("set timeout=30\n")

    def autoinstall(self, packages=()):
        args = type("Args", (), {"user": "tzumby", "name": "neo-agent-home"})
        return self.box.autoinstall(
            args, packages=list(packages), pubkey="ssh-ed25519 AAAAkey you@mac", password_hash="$6$salt$hash",
            host_key="-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----\n",
            host_pub="ssh-ed25519 AAAAhost neo-agent-home", ssid='Home "5G"', wifi_password="pa'ss: word#1",
        )

    def test_autoinstall_config(self):
        dumped = yaml.dump(self.autoinstall(["wpasupplicant"]), Dumper=self.box.Dumper, sort_keys=False, width=1000)
        config = yaml.safe_load(dumped)["autoinstall"]
        self.assertEqual(config["shutdown"], "poweroff")
        self.assertEqual(config["storage"], {"layout": {"name": "direct"}})
        self.assertEqual(config["apt"]["fallback"], "offline-install")
        self.assertEqual(config["ssh"], {"install-server": True, "authorized-keys": ["ssh-ed25519 AAAAkey you@mac"], "allow-pw": False})
        self.assertEqual(config["identity"]["username"], "tzumby")
        self.assertEqual(config["packages"], ["wpasupplicant"])
        self.assertTrue(config["user-data"]["ssh_keys"]["ed25519_private"].startswith("-----BEGIN OPENSSH"))
        # The installer checks user-data against cloud-init's schema and stops
        # on an error (ssh_genkeytypes: [] is one), with nobody to see it.
        self.assertEqual(set(config["user-data"]), {"ssh_deletekeys", "ssh_keys"})
        self.assertNotIn("packages", self.autoinstall()["autoinstall"])

    def files_written(self) -> dict:
        """The late-commands' files, decoded."""
        import base64
        import re

        written = {}
        for command in self.autoinstall()["autoinstall"]["late-commands"]:
            match = re.fullmatch(r"umask 077 && echo (\S+) \| base64 -d > /target(\S+) && chmod (\d+) /target\2", command)
            if match:
                written[match[2]] = (base64.b64decode(match[1]).decode(), match[3])
        return written

    def test_sudoers_matches_the_home_role(self):
        access = yaml.safe_load((ANSIBLE / "roles" / "home" / "tasks" / "access.yml").read_text())
        task = next(t for t in access if t["ansible.builtin.copy"]["dest"] == "/etc/sudoers.d/90-neo-admin")
        # Ansible keeps a template's trailing newline.
        role = Environment(keep_trailing_newline=True).from_string(task["ansible.builtin.copy"]["content"])
        role = role.render(home_admin_user="tzumby")
        self.assertEqual(self.files_written()["/etc/sudoers.d/90-neo-admin"], (role, "0440"))

    def test_wifi_for_any_network_name_and_password(self):
        template, mode = self.files_written()["/etc/neo-agent/wifi-first-boot.yaml"]
        self.assertEqual(mode, "0600")
        netplan = yaml.safe_load(template.replace("@IFACE@", "wlp2s0"))
        wifi = netplan["network"]["wifis"]["wlp2s0"]
        self.assertEqual(wifi["access-points"], {'Home "5G"': {"password": "pa'ss: word#1"}})
        self.assertTrue(wifi["dhcp4"])
        open_network = yaml.safe_load(self.box.wifi_template("Cafe", "").replace("@IFACE@", "wlan0"))
        self.assertEqual(open_network["network"]["wifis"]["wlan0"]["access-points"], {"Cafe": {}})

    def test_first_boot_script_is_valid_shell(self):
        script, mode = self.files_written()["/usr/local/sbin/neo-wifi-first-boot"]
        self.assertEqual(mode, "0755")
        subprocess.run(["sh", "-n"], input=script, text=True, check=True)

    def test_home_mk_keeps_what_it_doesnt_change(self):
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / "home.mk"
            self.box.write_config(config, SSH_USER="tzumby", HOME_HOST_KEY="ssh-ed25519 AAAAhost")
            self.box.write_config(config, SSH_HOST="192.168.1.57")
            self.assertEqual(
                self.box.read_config(config),
                {"SSH_HOST": "192.168.1.57", "SSH_USER": "tzumby", "HOME_HOST_KEY": "ssh-ed25519 AAAAhost"},
            )


if __name__ == "__main__":
    unittest.main()
