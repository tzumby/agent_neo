"""Runs a Python program as root on a home desktop, over SSH: the program
goes in on stdin, its arguments on the command line, and stdout comes back.
(The EC2 desktop's scripts do the same over SSM.) Used by agentd-reset.py and
agentd-telemetry.py when they're given user@host instead of an instance id.
"""

import shlex
import subprocess
import sys


def is_ssh(desktop: str) -> bool:
    """user@host is a home desktop over SSH; i-… is the EC2 desktop."""
    return "@" in desktop


def run_root_python(desktop: str, program: str, args: list[str], timeout: int = 180) -> subprocess.CompletedProcess:
    remote = "sudo -n python3 - " + " ".join(shlex.quote(arg) for arg in args)
    command = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", desktop, remote]
    try:
        result = subprocess.run(command, input=program, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        sys.exit("Timed out waiting for the desktop. Check it: make agentd-logs PLATFORM=home")
    if result.returncode == 255:
        sys.exit(f"Can't reach {desktop} over SSH ({result.stderr.strip()[:300]}). Is it on? make home-find")
    return result
