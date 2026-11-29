"""Stores a deployment secret in this Mac's login Keychain, for a home desktop
(the EC2 desktop's live in SSM Parameter Store). Ansible's neo_secret lookup
reads them back (ansible/lookup_plugins/neo_secret.py).

Each is a generic password: the service is the secret's name
(/neo-agent/<env>/...), the account is neo-agent. The value goes to
/usr/bin/security on its standard input, hex-encoded, so it never appears
in a command line (ps) or a shell's history. NEO_AGENT_KEYCHAIN names another
keychain file (the tests).
"""

import os
import re
import subprocess
import sys

ACCOUNT = "neo-agent"
NAME = re.compile(r"/[A-Za-z0-9_./-]+")
SECURITY = "/usr/bin/security"


def keychain() -> list[str]:
    path = os.environ.get("NEO_AGENT_KEYCHAIN", "")
    if path and not re.fullmatch(r"[^\s'\"]+", path):
        sys.exit("NEO_AGENT_KEYCHAIN can't contain spaces or quotes.")
    return [path] if path else []


def store(name: str, value: str) -> None:
    if not NAME.fullmatch(name):
        sys.exit(f"Not a secret name: {name!r} (expected /neo-agent/<env>/...).")
    if not os.path.exists(SECURITY):
        sys.exit("The Keychain is macOS's: on another machine, keep a home desktop's secrets in SSM (PLATFORM=aws).")
    # security -i reads commands from stdin; -U replaces an existing item.
    command = " ".join(["add-generic-password", "-U", "-a", ACCOUNT, "-s", name, "-X", value.encode().hex(), *keychain()])
    subprocess.run([SECURITY, "-i"], input=command + "\n", text=True, capture_output=True, check=False)
    # Its exit status doesn't say whether the command worked: read it back.
    if read(name) != value:
        sys.exit(f"Couldn't store {name} in the Keychain (is it unlocked?).")


def read(name: str) -> str | None:
    result = subprocess.run(
        [SECURITY, "find-generic-password", "-a", ACCOUNT, "-s", name, "-w", *keychain()],
        capture_output=True,
        text=True,
        check=False,
    )
    return result.stdout.rstrip("\n") if result.returncode == 0 else None
