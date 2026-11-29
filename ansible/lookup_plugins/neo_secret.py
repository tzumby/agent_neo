# A deployment secret (a model key, the Tailscale auth key, the APNs key),
# read on the controller and never by the desktop: from SSM Parameter Store
# for the EC2 desktop, or from this Mac's login Keychain for a home host
# (group_vars: neo_secrets_backend).

DOCUMENTATION = r"""
name: neo_secret
short_description: A deployment secret from SSM Parameter Store or the macOS Keychain
description:
  - With O(backend=ssm), the same as M(amazon.aws.ssm_parameter) with decryption.
  - With O(backend=keychain), the generic password whose service is the name and whose
    account is C(neo-agent), read with C(/usr/bin/security) from the login keychain
    (or the keychain file in E(NEO_AGENT_KEYCHAIN)). C(scripts/put-secret.py --store keychain)
    writes them.
options:
  _terms:
    description: The secret's name, e.g. /neo-agent/home/tailscale/auth_key.
    required: true
  backend:
    description: Where the secrets are.
    type: str
    choices: [ssm, keychain]
    default: ssm
  region:
    description: The AWS region (ssm only).
    type: str
  on_missing:
    description: A missing secret fails the lookup (error) or reads as empty (skip).
    type: str
    choices: [error, skip]
    default: error
"""

import os
import subprocess

from ansible.errors import AnsibleError
from ansible.plugins.loader import lookup_loader
from ansible.plugins.lookup import LookupBase

KEYCHAIN_ACCOUNT = "neo-agent"
# security(1)'s exit status when there's no such item.
KEYCHAIN_NOT_FOUND = 44


class LookupModule(LookupBase):
    def run(self, terms, variables=None, **kwargs):
        self.set_options(var_options=variables, direct=kwargs)
        on_missing = self.get_option("on_missing")
        if self.get_option("backend") == "ssm":
            ssm = lookup_loader.get("amazon.aws.ssm_parameter", loader=self._loader, templar=self._templar)
            if ssm is None:
                raise AnsibleError("The ssm backend needs the amazon.aws collection: run make galaxy.")
            options = {"on_missing": on_missing}
            if self.get_option("region"):
                options["region"] = self.get_option("region")
            return ssm.run(terms, variables, **options)
        return [keychain_read(name, on_missing) for name in terms]


def keychain_read(name, on_missing):
    command = ["/usr/bin/security", "find-generic-password", "-a", KEYCHAIN_ACCOUNT, "-s", name, "-w"]
    if os.environ.get("NEO_AGENT_KEYCHAIN"):
        command.append(os.environ["NEO_AGENT_KEYCHAIN"])
    try:
        result = subprocess.run(command, capture_output=True, text=True, check=False)
    except FileNotFoundError:
        raise AnsibleError(
            "The keychain backend reads macOS's Keychain with /usr/bin/security, so it runs on a Mac only."
        ) from None
    if result.returncode == KEYCHAIN_NOT_FOUND:
        if on_missing == "skip":
            return ""
        raise AnsibleError(f"{name} isn't in this Mac's Keychain. Store it with its make target (README).")
    if result.returncode != 0:
        # stderr names the item, never its value.
        raise AnsibleError(f"Reading {name} from the Keychain failed: {result.stderr.strip()}")
    return result.stdout.rstrip("\n")
