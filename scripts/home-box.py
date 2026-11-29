#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = ["passlib==1.7.4", "pyyaml==6.0.2"]
# ///
"""A home desktop: its installer USB stick, finding it on your LAN, and home.mk
(the Makefile's record of it, for PLATFORM=home).

  scripts/home-box.py usb --iso ubuntu-26.04-live-server-amd64.iso [--name neo-agent-home] [--user you]
  scripts/home-box.py find
  scripts/home-box.py init --host 192.168.1.50 --user you

usb (make home-usb) makes an Ubuntu Server 26.04 installer that needs no
screen, keyboard or network cable. Booted on the machine, it erases its disk,
installs Ubuntu from the stick alone (no download, so no WiFi needed during
the install), then powers off. On its first boot the machine joins your WiFi,
with SSH open to your key only, passwordless sudo for your account, and an
SSH host key made here, which is how `find` recognizes it. The ISO holds your
WiFi password and that host key: delete it once the stick is written.

find (make home-find) scans your LAN for that host key, then writes the
machine's address to home.mk and to ~/.ssh/known_hosts.

init (make home-init) records a machine you installed yourself.
"""

import argparse
import base64
import getpass
import ipaddress
import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import yaml
from passlib.hash import sha512_crypt

import keychain_store

ROOT = Path(__file__).resolve().parents[1]
USERNAME = re.compile(r"[a-z_][a-z0-9_-]{0,31}")
HOSTNAME = re.compile(r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?")
CONFIG_KEYS = ("SSH_HOST", "SSH_USER", "HOME_HOST_KEY")

# --- home.mk -----------------------------------------------------------------


def read_config(path: Path) -> dict:
    values = {}
    if path.exists():
        for line in path.read_text().splitlines():
            match = re.fullmatch(r"([A-Z_]+)\s*:=\s*(.*)", line.strip())
            if match:
                values[match[1]] = match[2]
    return values


def write_config(path: Path, **changes) -> None:
    values = read_config(path) | {key: value for key, value in changes.items() if value is not None}
    lines = [
        "# Your home desktop, for the Makefile (PLATFORM=home). Written by",
        "# scripts/home-box.py (make home-usb, home-find, home-init); not in git.",
    ]
    lines += [f"{key} := {values[key]}" for key in CONFIG_KEYS if key in values]
    lines += [f"{key} := {value}" for key, value in values.items() if key not in CONFIG_KEYS]
    path.write_text("\n".join(lines) + "\n")


# --- The installer -----------------------------------------------------------


def xorriso(*args: str) -> str:
    result = subprocess.run(["xorriso", *args], capture_output=True, text=True)
    if result.returncode != 0:
        sys.exit(f"xorriso failed:\n{result.stderr[-1500:]}")
    return result.stdout


def iso_find(iso: Path, under: str, pattern: str) -> list[str]:
    out = xorriso("-indev", str(iso), "-find", under, "-name", pattern)
    return [line.strip().strip("'") for line in out.splitlines() if line.strip().startswith(("'/", "/"))]


def iso_read(iso: Path, inside: str, scratch: Path) -> str:
    dest = scratch / inside.strip("/").replace("/", "_")
    xorriso("-osirrox", "on", "-indev", str(iso), "-extract", inside, str(dest))
    return dest.read_text(errors="replace")


def check_iso(iso: Path, scratch: Path) -> list[str]:
    """Is it Ubuntu Server 26.04 for amd64, and can it set up WiFi offline?
    Returns the packages the install must add from the ISO's pool."""
    info = iso_read(iso, "/.disk/info", scratch).strip()
    if not re.search(r"Ubuntu-Server 26\.04", info) or "amd64" not in info:
        sys.exit(f"{iso.name} is {info!r}: this needs Ubuntu Server 26.04 for amd64 (ubuntu.com/download/server).")
    print(f"ISO: {info}")

    # The installed system is the ISO's server layers: casper/*.manifest.full
    # lists each one's packages (*.manifest only the difference from the layer
    # below; the .installer layers are the live installer's).
    layers: set[str] = set()
    for manifest in iso_find(iso, "/casper", "*.manifest.full"):
        if ".installer" in manifest:
            continue
        for line in iso_read(iso, manifest, scratch).splitlines():
            if line.split() and not line.startswith(("---", "+++", "@@")):
                layers.add(line.split()[0].lstrip("+").split(":")[0])

    packages = []
    # wpa_supplicant joins the WiFi network on first boot. Ubuntu Server 26.04's
    # layers leave it out; the ISO's pool has it, for installs like this one.
    if "wpasupplicant" in layers:
        pass
    elif iso_find(iso, "/pool", "wpasupplicant_*.deb"):
        packages.append("wpasupplicant")
    else:
        sys.exit(
            "This ISO has no wpasupplicant to install offline, so the machine couldn't join your WiFi.\n"
            "Use another Ubuntu Server 26.04 ISO, or connect the machine by cable for the install."
        )
    # The WiFi card's firmware (Intel's iwlwifi) comes with the kernel's firmware.
    if not (any(name.startswith("linux-firmware") for name in layers) or iso_find(iso, "/pool", "linux-firmware*.deb")):
        if layers:
            sys.exit("This ISO has no linux-firmware, which the WiFi card needs. Use another Ubuntu Server 26.04 ISO.")
        print("Note: couldn't confirm the ISO includes linux-firmware (the WiFi card's firmware).")
    return packages


def patch_grub(text: str) -> str:
    """Boot straight into the install: `autoinstall` on the kernel command line
    skips the "Continue with autoinstall?" prompt, which nobody could answer."""
    lines, kernels = [], 0
    for line in text.splitlines(keepends=True):
        if re.match(r"\s*linux\s+/casper/", line):
            kernels += 1
            if "autoinstall" not in line:
                line = line.replace(" ---", " autoinstall ---", 1) if " ---" in line else line.rstrip("\n") + " autoinstall\n"
        lines.append(line)
    if not kernels:
        sys.exit("Couldn't find the installer's kernel line in the ISO's /boot/grub/grub.cfg.")
    text = "".join(lines)
    if re.search(r"^set timeout=\d+", text, flags=re.M):
        return re.sub(r"^set timeout=\d+", "set timeout=5", text, flags=re.M)
    return "set timeout=5\n" + text


def literal_strings(dumper: yaml.SafeDumper, value: str):
    style = "|" if "\n" in value else None
    return dumper.represent_scalar("tag:yaml.org,2002:str", value, style=style)


class Dumper(yaml.SafeDumper):
    pass


Dumper.add_representer(str, literal_strings)


def b64(text: str) -> str:
    return base64.b64encode(text.encode()).decode()


def write_file(path: str, content: str, mode: str) -> str:
    """A late-command that writes a file into the installed system."""
    return f"umask 077 && echo {b64(content)} | base64 -d > /target{path} && chmod {mode} /target{path}"


WIFI_SCRIPT = """#!/bin/sh
# First boot of a home desktop made by make home-usb: joins the WiFi network
# it was given, on whichever wireless interface this machine has, then
# removes itself. (The Ansible home role takes over from there.)
set -eu
TEMPLATE=/etc/neo-agent/wifi-first-boot.yaml
[ -f "$TEMPLATE" ] || exit 0
IF=
for _ in $(seq 90); do
  IF=$(ls /sys/class/net | grep '^wl' | head -n 1 || true)
  [ -n "$IF" ] && break
  sleep 1
done
if [ -z "$IF" ]; then
  echo "neo-wifi-first-boot: no wireless interface (is its firmware installed?)" >&2
  exit 1
fi
umask 077
sed "s/@IFACE@/$IF/" "$TEMPLATE" > /etc/netplan/60-neo-agent-wifi.yaml
netplan apply
rm -f "$TEMPLATE"
systemctl disable neo-wifi-first-boot.service
"""

WIFI_UNIT = """# Written by make home-usb.
[Unit]
Description=Join the WiFi network make home-usb was given (first boot)
ConditionPathExists=/etc/neo-agent/wifi-first-boot.yaml
Wants=systemd-networkd.service
After=systemd-networkd.service systemd-udevd.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/neo-wifi-first-boot

[Install]
WantedBy=multi-user.target
"""


def wifi_template(ssid: str, password: str) -> str:
    # JSON strings are valid YAML double-quoted strings: any SSID or password.
    point = f"        {json.dumps(ssid)}:\n" + (f"          password: {json.dumps(password)}\n" if password else "          {}\n")
    return (
        "# Written by make home-usb: the WiFi network to join (root only: it has the password).\n"
        "network:\n  version: 2\n  wifis:\n    \"@IFACE@\":\n      dhcp4: true\n      access-points:\n" + point
    )


def autoinstall(args, *, packages, pubkey, password_hash, host_key, host_pub, ssid, wifi_password) -> dict:
    sudoers = f"{args.user} ALL=(ALL) NOPASSWD:ALL\n"
    config = {
        "version": 1,
        # Install from the stick alone: no installer update, no mirror needed.
        "refresh-installer": {"update": False},
        "apt": {"fallback": "offline-install", "geoip": False},
        "locale": "en_US.UTF-8",
        "keyboard": {"layout": "us"},
        "timezone": mac_timezone(),
        "source": {"id": "ubuntu-server", "search_drivers": False},
        "drivers": {"install": False},
        "oem": {"install": False},
        # A cable, if there ever is one, works too; nothing waits for it.
        "network": {
            "version": 2,
            "ethernets": {"wired": {"match": {"name": "en*"}, "dhcp4": True, "optional": True}},
        },
        # The largest disk that isn't the stick: erased, one ext4 partition.
        "storage": {"layout": {"name": "direct"}},
        "identity": {
            "hostname": args.name,
            "username": args.user,
            "realname": "Agent Neo admin",
            "password": password_hash,
        },
        "ssh": {"install-server": True, "authorized-keys": [pubkey], "allow-pw": False},
        # cloud-init, on first boot: the host key `make home-find` looks for
        # (given keys replace the generated ones; none are generated then).
        "user-data": {
            "ssh_deletekeys": True,
            "ssh_keys": {"ed25519_private": host_key, "ed25519_public": host_pub},
        },
        "late-commands": [
            "install -d -m 0755 /target/etc/neo-agent",
            write_file("/etc/sudoers.d/90-neo-admin", sudoers, "0440"),
            "curtin in-target -- visudo -cf /etc/sudoers.d/90-neo-admin",
            write_file("/etc/neo-agent/wifi-first-boot.yaml", wifi_template(ssid, wifi_password), "0600"),
            write_file("/usr/local/sbin/neo-wifi-first-boot", WIFI_SCRIPT, "0755"),
            write_file("/etc/systemd/system/neo-wifi-first-boot.service", WIFI_UNIT, "0644"),
            "curtin in-target -- systemctl enable neo-wifi-first-boot.service",
        ],
        # Off when done: with no screen, the power light going out is the sign.
        "shutdown": "poweroff",
    }
    if packages:
        config["packages"] = packages
    return {"autoinstall": config}


def mac_timezone() -> str:
    zone = os.path.realpath("/etc/localtime").partition("zoneinfo/")[2]
    return zone if re.fullmatch(r"[A-Za-z_]+(/[A-Za-z0-9_+-]+)*", zone) else "Etc/UTC"


def ssh_public_key(path: str | None) -> str:
    if path:
        candidates = [Path(path).expanduser()]
    else:
        candidates = [Path.home() / ".ssh" / name for name in ("id_ed25519.pub", "id_ecdsa.pub", "id_rsa.pub")]
    for candidate in candidates:
        if candidate.is_file():
            print(f"SSH key: {candidate}")
            return candidate.read_text().strip()
    agent = subprocess.run(["ssh-add", "-L"], capture_output=True, text=True)
    if agent.returncode == 0 and agent.stdout.strip():
        print("SSH key: the first one in your SSH agent (ssh-add -L)")
        return agent.stdout.splitlines()[0].strip()
    sys.exit("No SSH public key: make one with ssh-keygen -t ed25519, or pass --ssh-key FILE.pub.")


def ask_wifi(ssid: str | None) -> tuple[str, str]:
    ssid = ssid or input("WiFi network name (SSID): ").strip()
    if not ssid:
        sys.exit("No WiFi network name.")
    password = getpass.getpass(f"WiFi password for {ssid} (input hidden; empty for an open network): ")
    if password and getpass.getpass("Again, to check: ") != password:
        sys.exit("The two didn't match. Nothing written.")
    if password and not (8 <= len(password) <= 63 or re.fullmatch(r"[0-9a-fA-F]{64}", password)):
        sys.exit("A WPA password is 8 to 63 characters.")
    return ssid, password


def usb(args) -> None:
    if not USERNAME.fullmatch(args.user):
        sys.exit(f"{args.user!r} can't be a Linux user name (lowercase letters, digits, - and _). Pass --user.")
    if not HOSTNAME.fullmatch(args.name):
        sys.exit(f"{args.name!r} can't be a host name (lowercase letters, digits and -).")
    if not shutil.which("xorriso"):
        sys.exit("Needs xorriso, to rebuild the ISO: brew install xorriso")
    iso = Path(args.iso).expanduser()
    if not iso.is_file():
        sys.exit(f"No ISO at {iso}. Download Ubuntu Server 26.04 (amd64) from ubuntu.com/download/server.")
    out = Path(args.out).expanduser() if args.out else ROOT / "build" / "home-usb" / f"{args.name}.iso"

    with tempfile.TemporaryDirectory(prefix="neo-home-usb-") as directory:
        scratch = Path(directory)
        packages = check_iso(iso, scratch)
        pubkey = ssh_public_key(args.ssh_key)
        ssid, wifi_password = ask_wifi(args.ssid)

        # The desktop's SSH host key, made here so `find` can recognize it
        # and your Mac trusts it from the first connection.
        subprocess.run(
            ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", args.name, "-f", str(scratch / "host")], check=True
        )
        host_key = (scratch / "host").read_text()
        host_pub = (scratch / "host.pub").read_text().strip()

        # The console password, for a screen and keyboard if you ever need
        # one: random, kept in your Keychain. SSH never takes it.
        console = secrets.token_urlsafe(18)
        keychain_store.store(f"/neo-agent/{args.env}/console_password", console)

        config = autoinstall(
            args,
            packages=packages,
            pubkey=pubkey,
            password_hash=sha512_crypt.hash(console),
            host_key=host_key,
            host_pub=host_pub,
            ssid=ssid,
            wifi_password=wifi_password,
        )
        (scratch / "autoinstall.yaml").write_text(yaml.dump(config, Dumper=Dumper, sort_keys=False, width=1000))
        (scratch / "grub.cfg").write_text(patch_grub(iso_read(iso, "/boot/grub/grub.cfg", scratch)))

        out.parent.mkdir(parents=True, exist_ok=True)
        out.unlink(missing_ok=True)
        print(f"Writing {out} (a minute or two)...")
        xorriso(
            "-indev", str(iso), "-outdev", str(out),
            "-map", str(scratch / "autoinstall.yaml"), "/autoinstall.yaml",
            "-map", str(scratch / "grub.cfg"), "/boot/grub/grub.cfg",
            "-boot_image", "any", "replay",
        )  # fmt: skip
        out.chmod(0o600)

    write_config(args.config, SSH_USER=args.user, HOME_HOST_KEY=" ".join(host_pub.split()[:2]))
    print(f"""
Done: {out}
It has your WiFi password and the desktop's SSH host key: delete it once the
stick is written. The console password is in your Keychain as
/neo-agent/{args.env}/console_password (security find-generic-password -a neo-agent -s /neo-agent/{args.env}/console_password -w).

1. Write it to a USB stick (8 GB or more; everything on the stick is erased):
     diskutil list                      # find the stick, e.g. /dev/disk4
     diskutil unmountDisk /dev/diskN
     sudo dd if={out} of=/dev/rdiskN bs=4m      # Ctrl+T shows progress
   or use balenaEtcher.
2. Plug the stick into the mini PC and turn it on. It erases the mini PC's disk,
   installs (15-30 minutes) and powers off: the power light goes out.
3. Take the stick out, turn the mini PC on, wait two minutes, then:
     make home-find""")


# --- Finding it ----------------------------------------------------------------


def run(*command: str) -> str:
    result = subprocess.run(command, capture_output=True, text=True)
    return result.stdout.strip() if result.returncode == 0 else ""


def local_network(subnet: str | None) -> ipaddress.IPv4Network:
    if subnet:
        return ipaddress.IPv4Network(subnet, strict=False)
    interface = re.search(r"interface:\s*(\S+)", run("route", "-n", "get", "default"))
    if not interface:
        sys.exit("No default route on this Mac: is it on your network? Or pass --subnet 192.168.1.0/24.")
    address = run("ipconfig", "getifaddr", interface[1])
    mask = run("ipconfig", "getoption", interface[1], "subnet_mask")
    if not address or not mask:
        sys.exit(f"The default route goes through {interface[1]} (a VPN?): pass your LAN, e.g. --subnet 192.168.1.0/24.")
    network = ipaddress.IPv4Network(f"{address}/{mask}", strict=False)
    if network.num_addresses > 1024:
        network = ipaddress.IPv4Network(f"{address}/24", strict=False)
        print(f"Your LAN is large: scanning only {network} (or pass --subnet).")
    return network


def ssh_open(address: str) -> bool:
    try:
        with socket.create_connection((address, 22), timeout=0.8):
            return True
    except OSError:
        return False


def find(args) -> None:
    config = read_config(args.config)
    wanted = config.get("HOME_HOST_KEY", "")
    if not wanted.startswith("ssh-ed25519 "):
        sys.exit("home.mk has no desktop host key: find knows desktops made with make home-usb. Otherwise: make home-init.")
    network = local_network(args.subnet)
    print(f"Looking for SSH servers on {network}...")
    hosts = [str(host) for host in network.hosts()]
    with ThreadPoolExecutor(max_workers=128) as pool:
        listening = [host for host, up in zip(hosts, pool.map(ssh_open, hosts)) if up]
    found = None
    if listening:
        scan = run("ssh-keyscan", "-T", "3", "-t", "ed25519", *listening)
        for line in scan.splitlines():
            parts = line.split()
            if len(parts) >= 3 and " ".join(parts[1:3]) == wanted:
                found = parts[0]
                break
    if not found:
        others = f" ({', '.join(listening)} have SSH, but not its key)" if listening else ""
        sys.exit(
            f"Not found on {network}{others}. If it's still installing, wait for its power light to go out, take "
            "the stick out and turn it on again; its first boot takes a couple of minutes. Run this again then."
        )
    known = Path.home() / ".ssh" / "known_hosts"
    known.parent.mkdir(mode=0o700, exist_ok=True)
    subprocess.run(["ssh-keygen", "-R", found, "-f", str(known)], capture_output=True)
    with known.open("a") as f:
        f.write(f"{found} {wanted}\n")
    write_config(args.config, SSH_HOST=found)
    print(f"Found it at {found}; its host key is now in {known}.")
    print("Give it a fixed address (a DHCP reservation in your router), or run make home-find when it changes.")


def init(args) -> None:
    if not USERNAME.fullmatch(args.user):
        sys.exit(f"{args.user!r} isn't a Linux user name.")
    write_config(args.config, SSH_HOST=args.host, SSH_USER=args.user)
    print(f"Recorded {args.user}@{args.host} in {args.config}.")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--config", type=Path, default=ROOT / "home.mk", help="the Makefile's home.mk")
    commands = parser.add_subparsers(dest="command", required=True)

    make_usb = commands.add_parser("usb", help="build the installer ISO")
    make_usb.add_argument("--iso", required=True, help="Ubuntu Server 26.04 live server ISO (amd64)")
    make_usb.add_argument("--name", default="neo-agent-home", help="its host name (and name on your tailnet)")
    make_usb.add_argument("--env", default="home", help="the deployment's ENV (its Keychain names)")
    make_usb.add_argument("--user", default=getpass.getuser(), help="your admin account on it")
    make_usb.add_argument("--ssh-key", help="the SSH public key to let in (default: ~/.ssh/id_ed25519.pub, ...)")
    make_usb.add_argument("--ssid", help="the WiFi network to join (asked if not given)")
    make_usb.add_argument("--out", help="where to write the ISO (default: build/home-usb/<name>.iso)")
    make_usb.set_defaults(run=usb)

    make_find = commands.add_parser("find", help="find it on your LAN by its host key")
    make_find.add_argument("--subnet", help="the LAN to scan (default: this Mac's)")
    make_find.set_defaults(run=find)

    make_init = commands.add_parser("init", help="record a desktop you installed yourself")
    make_init.add_argument("--host", required=True)
    make_init.add_argument("--user", required=True)
    make_init.set_defaults(run=init)

    args = parser.parse_args()
    args.run(args)


if __name__ == "__main__":
    main()
