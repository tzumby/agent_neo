#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12"
# dependencies = ["boto3==1.43.123"]
# ///
"""Store a secret without echoing it: in SSM Parameter Store as a SecureString
(the EC2 desktop), or in this Mac's login Keychain (--store keychain, a home
desktop).

  scripts/put-secret.py /neo-agent/personal/llm/together_api_key
  scripts/put-secret.py --store keychain /neo-agent/home/tailscale/auth_key

For SSM it uses the AWS profile and region from the environment (the Makefile
sets both); the value stays inside this process, never passed to a subprocess,
written to disk or printed. For the Keychain it goes to /usr/bin/security on
its standard input (keychain_store.py), never on a command line.
"""

import argparse
import getpass
import os
import sys

import boto3

import keychain_store


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--store", choices=["ssm", "keychain"], default="ssm")
    parser.add_argument("name")
    args = parser.parse_args()
    name = args.name
    value = getpass.getpass(f"Value for {name} (input hidden): ").strip()
    if not value:
        sys.exit("Empty value, nothing stored.")
    if args.store == "keychain":
        keychain_store.store(name, value)
        print(f"Stored {name} in your Keychain.")
        return
    # boto3 ignores AWS_REGION (only AWS_DEFAULT_REGION), so pass it explicitly.
    region = os.environ.get("AWS_REGION") or os.environ.get("AWS_DEFAULT_REGION")
    response = boto3.client("ssm", region_name=region).put_parameter(
        Name=name, Value=value, Type="SecureString", Overwrite=True
    )
    print(f"Stored {name} in {region} (version {response['Version']}).")


if __name__ == "__main__":
    main()
