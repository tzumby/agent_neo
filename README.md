# Agent Neo

An AI agent with its own always-on Linux desktop (XFCE and Google Chrome) in
**your own AWS account**, or on
[a PC of yours at home](#running-it-at-home-a-mini-pc). You chat with it on your
[Tailscale](https://tailscale.com) tailnet, from a web app on a laptop or a
phone, or from the [iPhone and Mac apps](#the-iphone-and-mac-apps-optional).
It browses in its own logged-in Chrome, runs shell commands in a sandbox,
remembers what you tell it, and runs scheduled tasks. Anything risky waits for
your OK.

This is a trimmed edition of the full project, for one person. It leaves out
the model gateway, the push relay (agentd sends notifications itself — Web Push
to your browsers, APNs to the apps), Slack and Teams updates, the Cloudflare
and Datadog monitoring with its setup guide, the Cloudflare Access front door,
TestFlight and notarized app builds, and the tooling for running desktops for
other people.

## What gets deployed

In your AWS account, in one region:

- A VPC with private subnets. Outbound internet goes through a fck-nat
  instance (a t4g.nano), or AWS's NAT gateway with `enable_nat_gateway`.
- **One desktop** (a t3a.medium by default) in a private subnet: no public IP,
  no inbound rules, its own IAM role (SSM only) and its own KMS key for its
  disk. You administer it with SSM Session Manager only; there's no SSH.
- An S3 bucket for Terraform's state, one for Ansible's file transfers, and
  SSM parameters you create yourself: a Tailscale auth key and, optionally,
  your model key (Anthropic's, or Together AI's). Without one, the app asks
  for the model key the first time you open it.

On the desktop:

| | |
|---|---|
| **agentd** | The agent (`services/agentd`, Rust): the model loop, browser control over Chrome's DevTools Protocol, a sandboxed shell, memory, schedules and approvals. It calls the model provider directly with your key: Claude through Anthropic's API (Opus 4.6 by default, Opus 5.5 a pick in the app), or Together AI. |
| **tailnet-proxy** | The desktop's only presence on your tailnet (`services/tailnet-proxy`, Go, Tailscale's tsnet), at `https://neo-agent.<your tailnet>.ts.net`. It serves the web app, agentd's API and the desktop viewer, and port 5900 for the apps' take-over view. The rest of the VM, including the agent's commands, can't reach your other tailnet devices. |
| **The web app** | `apps/web` (static files, no build step): the chat, approval cards, the desktop (take over), schedules, keys and tokens, and settings. |
| Chrome, Xvfb, XFCE, x11vnc, noVNC | The desktop the agent works in, on localhost only. |
| Squid, nftables | The agent's shell reaches the internet only through an allowlisting proxy. A firewall keeps the shell away from Chrome's DevTools, VNC and the instance's AWS credentials. |

## What you need

- An AWS account, and a profile for it in AWS CLI v2 that can create VPCs,
  EC2, IAM roles, KMS keys, S3 buckets and SSM parameters. Starting from
  nothing? See [A new AWS account, once](#a-new-aws-account-once). You also
  need the [session-manager-plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html)
  (`brew install --cask session-manager-plugin`).
- Terraform ≥ 1.10 (`brew install hashicorp/tap/terraform`).
- Ansible ≥ 2.17, with boto3 in its Python.
- [uv](https://docs.astral.sh/uv/), for `scripts/put-secret.py`.
- Rust (rustup installs the pinned 1.93.1), [zig](https://ziglang.org) and
  `cargo install cargo-zigbuild`, to build agentd as a static Linux binary.
- Go ≥ 1.27, for tailnet-proxy.
- An Anthropic API key, from the [Claude Console](https://platform.claude.com)
  (billed per token; a Claude Pro or Max subscription doesn't include API use,
  and its sign-in may only be used in Claude's own apps). Or a
  [Together AI](https://api.together.ai) key: set `agentd_llm_provider:
  together` in `ansible/inventory/group_vars/desktop.yml`.
- A Tailscale account (the free personal plan is enough).
- Optional, for the iPhone and Mac apps: a Mac with Xcode 26 or later and an
  Apple Account (a free one works). See
  [The iPhone and Mac apps](#the-iphone-and-mac-apps-optional).

### A new AWS account, once

Give the agent an AWS account of its own, with nothing else in it. Whatever
goes wrong there, whether it's your mistake, the agent's or this project's,
can't touch your other AWS resources. The bill shows only this deployment,
and you can close the account when you're done.

1. **Sign up** at [aws.amazon.com](https://aws.amazon.com) (Create an AWS
   account). Use an email address that no other AWS account uses; a
   `you+neo@example.com` alias works with most mail providers. Choose the
   **Paid** plan. The Free plan launches only a short list of small instance
   types, and neither the desktop (t3a.medium) nor the NAT (t4g.nano) is on
   it. Step 4 upgrades the account anyway: enabling IAM Identity Center
   creates an AWS Organization.

   Already have an AWS Organization with IAM Identity Center? Then create the
   account from the management account instead (AWS Organizations → Add an
   AWS account). Assign yourself AdministratorAccess on it (the last part of
   step 4) and carry on from step 5. Set the budget (step 3) in the
   management account, filtered to the new account. The same goes for an
   account someone else gives you inside their organization, such as an
   employer's sandbox. In both cases the organization's service control
   policies (SCPs) apply to the account. They can block whole regions or
   services, even for an administrator, and step 6 shows what they block.

2. **Lock up the root user.** While signed in as root, add MFA (a passkey or
   an authenticator app) from the account menu (top right): Security
   credentials → Assign MFA device. Never create access keys for root. After
   step 4, you need root only for billing and account settings.

3. **Set a budget**, so you hear about a desktop you forgot to stop before
   the card statement arrives. Go to Billing and Cost Management → Budgets →
   Create budget → Monthly cost budget. Pick an amount a bit above the running
   cost (about $40/month, see [Cost](#cost)), say $60, and add your email.
   Then, from the account menu: Account → IAM user and role access to Billing
   information → Edit → Activate IAM Access, so the admin user from step 4
   can see costs too.

4. **Create an admin user in IAM Identity Center.** This way the CLI uses
   short-lived credentials that expire on their own, not long-lived access
   keys in `~/.aws/credentials`. First, pick the region you'll deploy to (top
   right of the console), since Identity Center lives in a single region.
   - IAM Identity Center → Enable. In a standalone account, this creates an
     AWS Organization with the account as its management account, which is
     expected.
   - Users → Add user, with your email. Accept the invitation email, then set
     a password and MFA.
   - Permission sets → Create permission set → Predefined permission set →
     AdministratorAccess. PowerUserAccess isn't enough, because Terraform
     creates an IAM role for the desktop.
   - AWS accounts → tick the account → Assign users or groups → your user →
     AdministratorAccess.
   - On the Dashboard, copy the AWS access portal URL
     (`https://d-xxxxxxxxxx.awsapps.com/start`).

5. **Add a CLI profile** on your machine. Your answers to the prompts look
   like this:

   ```
   $ aws configure sso
   SSO session name (Recommended): neo
   SSO start URL [None]: https://d-xxxxxxxxxx.awsapps.com/start
   SSO region [None]: ca-central-1          # where you enabled Identity Center
   SSO registration scopes [sso:account:access]:
     (a browser opens: sign in, allow, then pick the account and AdministratorAccess)
   Default client Region [None]: ca-central-1
   CLI default output format [None]: json
   Profile name [AdministratorAccess-123456789012]: neo-sandbox
   ```

   Check that the profile reaches the new account:

   ```sh
   aws sts get-caller-identity --profile neo-sandbox
   ```

   A sign-in lasts 8 hours by default. After that, run
   `aws sso login --profile neo-sandbox` again. Terraform, Ansible and the
   scripts all use this profile through `AWS_PROFILE`.

6. **Check the account with `make preflight`**, from this repository:

   ```sh
   export AWS_PROFILE=neo-sandbox AWS_REGION=ca-central-1
   make preflight
   ```

   It only reads, and creates nothing. It shows which account and identity
   you're using, then checks three things:
   - that you're allowed to make the calls the deployment makes in that
     region, under your IAM policies and your organization's SCPs;
   - that the desktop's instance type is offered in two availability zones
     there;
   - that EC2's vCPU quota covers the desktop and the NAT (4 vCPUs).

   Fix whatever it reports before `make bootstrap`:
   - **Blocked by an SCP.** When the SCPs block the region, it lists the
     regions they allow. Change `AWS_REGION` to one of them and run
     `make preflight` again. Anything else an SCP blocks needs the
     organization's administrator.
   - **Not allowed by your IAM policies.** Give your user or role
     AdministratorAccess (step 4).
   - **vCPU quota under 4.** New accounts can start with low EC2 limits. Go
     to Service Quotas → Amazon EC2 → Running On-Demand Standard (A, C, D, H,
     I, M, R, T, Z) instances → Request increase at account level, and ask
     for 8. Some SCPs also block reading the quota. If yours do, go ahead
     anyway: `make apply` fails with `VcpuLimitExceeded` if the quota is too
     low.

   The first instance launch in a new account, or in a region the account
   hasn't used before, can fail with `PendingVerification` while AWS checks
   the account. This usually clears within minutes but can take a few hours.
   Once it does, run `make plan` and `make apply` again.

### Tailscale, once

In the [admin console](https://login.tailscale.com/admin):

1. **DNS**: turn on MagicDNS and HTTPS Certificates.
2. **Access controls → Definitions → Tags → Create tag**, for the desktop.
   Set Tag name to `neo-agent` (without `tag:`) and Tag owner to
   `autogroup:admin`, then Save tag. In the JSON editor, that's
   `"tag:neo-agent": ["autogroup:admin"]` under `tagOwners`. A tagged device
   doesn't expire with your login.
3. **Settings → Keys → Generate auth key**, tagged `tag:neo-agent`, and
   pre-approved if you use device approval. tailnet-proxy only uses it the
   first time it joins; after that, the node keeps its own identity.
4. **Your devices**: install Tailscale on each laptop and phone you'll use
   the agent from ([tailscale.com/download](https://tailscale.com/download)),
   and sign in with the same account. Only devices on your tailnet can open
   the web app. The iPhone and Mac apps join the tailnet by themselves, so a
   device that only uses an app doesn't need the Tailscale app.

With the default access rules, every device of yours on the tailnet can reach
the desktop. If you share your tailnet with others, use `make tailscale-allow`
(below) or tighten your rules.

## Deploy

```sh
export AWS_PROFILE=<your profile> AWS_REGION=<region>   # e.g. us-east-1; default ca-central-1
make preflight       # the account, permissions, SCPs and quota (read-only)
make galaxy          # once: Ansible's AWS collections
make bootstrap       # once: the S3 bucket for Terraform's state
make init
make plan            # review what it will create
make apply           # VPC, NAT, the desktop (a few minutes)
make model-key       # optional: your Anthropic API key into SSM (hidden input; PROVIDER=together for Together's), or paste it in the app later
make tailscale-key   # paste the auth key from above
make deploy          # the desktop, agentd, then tailnet-proxy (first run: 15-20 minutes)
```

If `AWS_PROFILE` isn't set, the Makefile uses your `default` profile, which
on many machines points at some other account. Export it in every new shell.
`make preflight` shows which account you're about to deploy to, and warns you
when `AWS_PROFILE` isn't set.

Wait a minute or two after `make apply` for the desktop to register with SSM
before `make deploy`.

`make deploy` ends by printing the web app's address, for example:

```
ok: [i-0123456789abcdef0] => {
    "msg": "The web app: https://neo-agent.tail1234.ts.net (open it on a device on your tailnet)"
}
```

Open it in a browser on any of your devices that has Tailscale running (step
4 of [Tailscale, once](#tailscale-once)). The first load can be slow while
Tailscale issues the site's certificate. You don't need to know your
tailnet's name: `make url` prints the address again whenever you need it. On
a phone, add the page to your Home Screen to use it like an app.

Settings you might change are in `terraform/personal/variables.tf`. Copy
`terraform.tfvars.example` to `terraform.tfvars` to set them. These are the
instance type, disk size, `desktop_arch` (`arm64` is about 13% cheaper; build
with `DESKTOP_ARCH=arm64` too), the tailnet hostname and the NAT. `ENV=<name>`
on every `make` gives a second, separate deployment in the same account.

## Running it at home (a mini PC)

The desktop can also run on an x86_64 PC on your home network, such as a mini
PC on WiFi, instead of in AWS. It's the same desktop, agent, web app and apps,
on the same tailnet. `PLATFORM=home` on every `make` picks it; without it,
everything is as above. What's different at home:

- **No AWS, no Terraform.** Your Mac reaches it over SSH, with your key and
  your account only. The agent's accounts can't log in.
- **Secrets live in your Mac's login Keychain** (`/neo-agent/home/...`), not
  SSM: `make tailscale-key`, `make model-key` and the rest put them there.
- **An inbound firewall** lets in SSH from your LAN and tailnet-proxy's
  WireGuard (UDP 41641, so your phone connects directly when it's home), and
  nothing else. The agent's browser and shell can't reach your LAN: private
  IPv4 addresses are blocked as on AWS, and at home they get no IPv6 at all,
  because LAN devices have global IPv6 addresses.
- **It never sleeps**, and WiFi power saving is off.
- **The disk isn't encrypted** (an unattended machine has nobody to type a
  passphrase at boot), and there are no snapshots. Anyone who takes the PC
  can read the chat, the saved keys and Chrome's sign-ins.

**One desktop at a time.** The apps connect to whichever desktop is online,
and the two share nothing: each has its own chat, memories, keys and Chrome
sign-ins. Stop one (`make stop`, or `PLATFORM=home make stop`) before you use
the other. At home the web app is at `https://neo-agent-home.<tailnet>.ts.net`.

**What you need**, besides [Tailscale, once](#tailscale-once) and the build
tools from [What you need](#what-you-need) (Ansible, uv, Rust with
cargo-zigbuild, Go; not the AWS CLI or Terraform):

- An x86_64 PC with 4 GB of RAM or more (8 GB or more is comfortable) and a
  disk of 32 GB or more that it can have entirely. WiFi or Ethernet.
- A USB stick of 8 GB or more.
- `brew install xorriso`, to build the installer.
- An SSH key on your Mac: `~/.ssh/id_ed25519.pub`, or make one with
  `ssh-keygen -t ed25519`. Your key is root on the desktop (passwordless sudo,
  as your AWS profile is for the EC2 desktop), so give it a passphrase.

### Install Ubuntu, with no screen

`make home-usb` builds an Ubuntu Server 26.04 installer that needs no screen,
no keyboard and no network during the install. It erases the PC's disk,
installs Ubuntu from the stick alone, then powers off. On its first boot the
PC joins your WiFi, with SSH open to your key and an SSH host key made on your
Mac, so `make home-find` can pick it out on your LAN.

```sh
export PLATFORM=home     # in every new shell, like AWS_PROFILE for AWS
cd ~/Downloads
curl -LO https://releases.ubuntu.com/26.04/ubuntu-26.04.1-live-server-amd64.iso
curl -s https://releases.ubuntu.com/26.04/SHA256SUMS | grep live-server | shasum -a 256 -c --ignore-missing
cd -
make home-usb ISO=~/Downloads/ubuntu-26.04.1-live-server-amd64.iso
```

It asks for your WiFi network's name and password (twice). The account on the
PC is your Mac's user name (`SSH_USER=<name>` for another), with the key
`~/.ssh/id_ed25519.pub` (`SSH_KEY=<file.pub>` for another). The network must
take a WPA2 password (a WPA2/WPA3 network is fine; WPA3-only isn't), and the
PC's card must see it: the GB-BXi3-5010's dual-band Intel card does 2.4 and 5 GHz
(Ubuntu Server includes its firmware).

Then:

1. **Write the stick.** `make home-usb` prints the `diskutil` and `dd`
   commands, or use [balenaEtcher](https://etcher.balena.io). Everything on
   the stick is erased.
2. **Install.** Plug the stick into the PC and turn it on. With nothing
   bootable on its disk, the PC boots the stick on its own, erases its disk,
   installs (15 to 30 minutes) and **powers off: the power light goes out**.
   If its disk has an operating system on it, see
   [below](#if-its-disk-already-has-an-operating-system) first.
3. **Take the stick out**, or the next boot installs again. Turn the PC on and
   wait two minutes.
4. **Find it:** `make home-find`. It scans your LAN for the host key, then
   records the address in `home.mk` and in `~/.ssh/known_hosts`. Give the PC
   a fixed address with a DHCP reservation in your router. When the address
   changes, run `make home-find` again.
5. **Delete the ISO** (`rm build/home-usb/*.iso`) and erase the stick
   (`diskutil eraseDisk FAT32 STICK MBR /dev/diskN`): both hold your WiFi
   password and the desktop's host key.

#### If its disk already has an operating system

The installer erases the disk, but the PC has to boot the stick first, and
most PCs boot their own disk first. Without a screen and keyboard:

1. **Try it anyway.** Some BIOSes boot a USB stick first. Plug the stick in,
   turn the PC on and wait 45 minutes. If the light goes out, it worked:
   carry on from step 3 above. If it's still on, the old system booted: hold
   the power button for 5 seconds to turn it off.
2. **If you can log in to the old system** (Linux, over SSH, as an admin;
   `nmap -p 22 <your LAN>/24` finds it, and its WiFi card's maker shows in
   `arp -a`), plug the stick into the PC first, then over SSH:

   ```sh
   lsblk -d -o NAME,SIZE,TRAN,MODEL   # the PC's own disk is sata (or nvme), the stick usb
   sudo wipefs -a -f /dev/sdX         # that disk, not the stick: its partition tables go
   sudo poweroff
   ```

   The old system keeps running until it powers off. Then turn the PC on:
   with nothing bootable on its disk, it boots the stick.
3. **Otherwise, blank the disk on your Mac.** The GB-BXi3-5010 takes an
   mSATA SSD, so you need an mSATA-to-USB adapter (a few dollars; a 2.5"
   drive, which the GB-BXi3H-5010 can also have, needs a SATA-to-USB one).
   - Unplug the PC, undo the screws on its bottom and take the SSD out.
   - Connect it to your Mac through the adapter. If macOS says it can't
     read the disk, click **Ignore**.
   - `diskutil list external` and find the SSD by its size: it's marked
     `(external, physical)`. Be sure, because the next command erases
     whichever disk you name.
   - `diskutil zeroDisk short /dev/diskN` wipes its partition tables in a
     second or two, so nothing on it can boot.
   - `diskutil eject /dev/diskN`, put the SSD back and close the PC. Step 2
     above then boots the stick on its own.

   With two drives (an mSATA and a 2.5"), the installer uses the larger one:
   blank both, or take out the one you don't want.

When it goes wrong:

- **The light is still on after an hour.** Either the install stopped on an
  error, or the PC booted an old system from its disk instead of the stick
  (see [above](#if-its-disk-already-has-an-operating-system)). Without a
  screen there's nothing to see. With a TV and a USB keyboard, you can press
  F12 at power on to pick the stick (on a Gigabyte BRIX; other makers use
  F11, F8 or Esc).
- **`make home-find` doesn't find it.** The WiFi name or password was wrong,
  or the network is WPA3-only. Plug it into your router with a cable: the
  installer set up wired DHCP too, and `make home-find` finds it there. Then
  look with `make shell` and `systemctl status neo-wifi-first-boot`. The WiFi
  settings are in `/etc/netplan/60-neo-agent-wifi.yaml`, or still in
  `/etc/neo-agent/wifi-first-boot.yaml` if no wireless card showed up. Fix
  them with `sudo nano` and `sudo netplan apply`.
- **After a power cut, it stays off** until you press its button. The BIOS
  setting that powers it on after a power loss (often "Restore on AC power
  loss", under Power or Chipset) needs a screen once.
- **The console password**, if you ever have a screen and keyboard, is in your
  Keychain: `security find-generic-password -a neo-agent -s /neo-agent/home/console_password -w`.
  SSH never takes it.

Already have Ubuntu Server 26.04 on it, installed with a screen? Then record
it, and run the one-time setup, which asks for your sudo password once, copies
your key and turns SSH passwords off:

```sh
make home-init SSH_HOST=<its address> SSH_USER=<your account on it>
make home-bootstrap
```

### Deploy at home

```sh
export PLATFORM=home
make galaxy          # once: Ansible's collections
make tailscale-key   # a new auth key, tagged tag:neo-agent, into your Keychain
make model-key       # optional, as for AWS: or paste it in the app later
make preflight       # the PC: Ubuntu 26.04, memory, disk, network, the Tailscale key (read-only)
make deploy          # the desktop, agentd, tailnet-proxy (first run: 30-40 minutes on a mini PC)
make url             # https://neo-agent-home.<tailnet>.ts.net
```

The rest works as it does on AWS: `make shell`, `viewer`, `cdp` and
`agentd-logs` go over SSH, and so do `agentd-reset`, `agentd-telemetry`,
`screenshot` and the updates in [Updating](#updating). `make stop` powers
the PC off; to start it, press its power button (it can't be woken over
WiFi).

- Use WiFi or Ethernet, not both on the same network: the hardening's strict
  reverse-path filter can drop replies that arrive on the other interface.
- The agent can't reach your LAN, but it can reach your home's own public IP
  address, which your router answers. Don't expose your router's admin page
  on its internet side.

## Using it

For an existing desktop, `make deploy` updates the browser firewall,
worker launcher, API, and web app in order. Rebuild the native apps to use
the current approval and settings screens.

- **Chat**: ask for something. The agent works in its own browser and shell.
  Three dots mean it's working, with how long it's been at it. You can keep
  sending meanwhile: a message sent while the agent works, or waits on a
  card, is queued and runs after the current task, in order (✕ removes it).
  Stop cancels the task, or gives up on the card it waits on, and drops the
  queued messages. On anything with three or more steps the agent writes a
  **plan**, which shows as a checklist that ticks off as it goes.
- **Conversations**: several chats, each with its own history, browser window
  and cards; memory, keys, schedules and settings are shared. Up to three
  work at the same moment (`MAX_PARALLEL_TASKS`); more wait their turn.
- **Agents**: one per project, each with its own Chrome (so its own Google
  account and sign-ins), conversations, memory, keys and schedules. **New
  agent** in the app takes a name, a colour and what it's for; open its
  browser from its page to sign in. The app's list of agents shows what
  each one is doing, and **Needs you** lists every agent's cards. Your main
  agent sees them: ask it "what is Research working on?", or "ask Research
  to …" (a job, in a conversation of Research's that the row in your chat
  opens), or to wait for Research's answer and carry on with it. After the
  main agent has read a page or another agent's work, a message from it to
  an agent waits for your OK on a card. A plan you approve can name an
  agent and a site, and an agent's page lists sites it may click and type on
  without asking. A home desktop has room for 5 (`agentd_agent_slots` in
  `ansible/inventory/group_vars/home.yml`); the AWS desktop has none unless
  you set it, as each agent's Chrome takes about half a gigabyte. Delete one
  on its page, with its name typed: its data, Chrome profile and files go.
- **Long tasks**: there's no cap on steps. Instead, a **supervisor** checks on a
  running task every 30 minutes of work or 60 model turns, whichever comes
  first (`agentd_review_every_minutes`, `agentd_review_every_steps`). The
  supervisor is a separate model call that sees your request, the plan and
  what the agent did since the last check. If it's progressing, nothing
  happens. If it's going in circles, the agent gets advice. If it looks stuck,
  you get a **Looks stuck** card with the reason: **Keep going** or **Stop**
  (Stop ends with what's done and what's left). A stuck scheduled run, with
  nobody to ask, stops with that summary.
- **Approval cards** show the command or browser input the agent wants to
  run. All browser clicks, typing, and key presses need review. Typing and
  submitting are separate actions. Auto approve applies to eligible worker
  commands and schedule setup. Saved keys, direct network access, and new
  proxy sites each need explicit approval. System administration is available
  to the owner through SSM.
- **Signing in to sites**: when a site needs you (a login, 2FA, a CAPTCHA),
  an "Action needed" card offers **Take over**. That opens the desktop in the
  page, and the agent carries on when you're done. Chrome stays signed in.
- **Keys and tokens** go to the desktop through a secure card or the Keys
  screen. Review the exact command before granting a key. The approved
  worker gets the credential for that command, through the proxy. The
  command runs in the agent's workspace, so anything the agent put there
  that the command uses (a tool it installed, a repository's git config or
  hooks, package scripts) runs with the key too.
- **Local servers**: the agent's commands can reach the internet only
  through the proxy, and nothing on the desktop itself, not even a dev server
  the same command started. Run those checks on your own computer.
- **Schedules**: "every weekday at 8, summarize my inbox" or "tomorrow at 9,
  check PR 12". Each run is an ordinary task with the saved instructions, and
  its answer lands in the chat. The Schedules page pauses and cancels them.
- **Notifications**: under Settings → Notifications, turn them on for each
  device you use. You get one when a card needs you (an approval, a key, a
  stuck task), when Action needed comes up, when a chat task that ran over a
  minute finishes, and when a scheduled run finds something. agentd sends
  them by Web Push, encrypted to your browser, with no relay and no app-store
  account. On iPhone or iPad, add the web app to your Home Screen first (Share
  → Add to Home Screen), open it from there, then turn them on. iOS only
  allows Web Push for Home Screen apps. `agentd_push_contact` sets the contact
  address the push services see. The iPhone and Mac apps get the same
  notifications over APNs once you set up a key
  ([Notifications for the apps](#notifications-for-the-apps-optional)).
- **Memory** keeps inferred notes across conversations. To save a standing
  instruction in chat, send `remember rule: …`, `remember preference: …`,
  or `remember fact: …` (any letter case). Use `forget #ID` to remove an
  exact memory. Neither cancels a card waiting for your approval. The
  Apple apps provide a Memory screen for confirmation, editing, import, and export.
  Imported memories stay hints until you confirm or edit them there.
- **Skills** (`services/agentd/skills`) are how-tos the agent reads when it
  needs them. They cover installing software (Nix, no `curl | bash`), Python
  with uv, Node, git and GitHub, opencode with Together AI, and deploying to Fly.

From your machine, over SSM:

```sh
make url            # the web app's address on your tailnet
make viewer         # the desktop in your browser: http://localhost:6080/vnc.html
make shell          # a shell on the desktop
make screenshot     # → screenshots/<instance-id>.png
make agentd-logs    # agentd's recent log
make agentd-telemetry            # where the model tokens went, per task (DAYS=7)
make agentd-telemetry TASK=<id>  # one task call by call: tokens, cache, tools
make cdp            # Chrome's DevTools on localhost:9222, for scripts/browser.py
make stop / start   # stop the desktop when you don't need it (the disk stays)
make agentd-reset   # wipe the chat, memories, schedules, keys and Chrome's profile (asks first)
make agentd-reset AGENTS=1       # …on a desktop with agents: they go too, with their Chromes' sign-ins
```

## The iPhone and Mac apps (optional)

Native apps for iPhone (iOS 26 or later) and Mac (macOS 15.6 or later, Apple
silicon), in `apps/apple`. They have the same chat as the web app: plans,
approval cards, **Looks stuck**, keys and schedules. Take over shows the desktop
natively, with the phone's keyboard and gestures or the Mac's keyboard and
pointer. The apps also have a Memory screen and push notifications if you set
up an APNs key
([Notifications for the apps](#notifications-for-the-apps-optional)).

Each app has its own Tailscale node built in. You sign in with your Tailscale
account inside the app, and it finds your desktop by its tag (`tag:neo-agent`).
The device doesn't need the Tailscale app.

**What you need**, on a Mac:

- Xcode 26 or later, from the App Store. Open it once to finish installing.
- XcodeGen: `brew install xcodegen`.
- Go, as for the deploy (it builds TailscaleKit).
- Your Apple Account in Xcode: **Xcode → Settings → Accounts → +**. A free
  account works for building and running. Apps it signs stop opening after 7
  days, until you run `make app-device` or `make app-mac` again. With the Apple
  Developer Program ($99 a year), they last a year — and only a paid account
  can create the APNs key that notifications need (below).

**Build and install:**

1. Once, build the Tailscale node the apps embed (needs Go; a few minutes):

   ```sh
   make app-tailscalekit
   ```

2. Find your Apple team ID. With no `APPLE_TEAM_ID` set, this lists the teams
   your Mac can sign for:

   ```sh
   make app-project
   ```

   It prints a line like `export APPLE_TEAM_ID=A1B2C3D4E5` for each. Run the one
   you want (export it in every new shell, like `AWS_PROFILE`):

   ```sh
   export APPLE_TEAM_ID=<your team ID>
   ```

3. Build and install:

   ```sh
   make app-mac            # the Mac app → /Applications, then opens it
   make app-device         # the iPhone app → your iPhone (connected by cable)
   ```

These builds have **no notifications** — that keeps them working on a free
account (a free "Personal Team" can't use the Push Notifications capability, so
a push build fails to sign). To add notifications, see
[Notifications for the apps](#notifications-for-the-apps-optional). The apps'
bundle ID is `dev.neoagent.app.<your team ID>`; set `APP_BUNDLE_ID` to use another.

**The iPhone, the first time:**

1. Connect it to the Mac with a cable, unlock it, and tap **Trust**.
2. Run `make app-device`. If it says Developer Mode is off, turn it on: on the
   iPhone, **Settings → Privacy & Security → Developer Mode** (the iPhone
   restarts). The setting only shows once a Mac with Xcode has seen the phone.
   Then run `make app-device` again.
3. With a free account, the iPhone won't open the app until you trust your
   certificate: **Settings → General → VPN & Device Management →** your Apple
   ID **→ Trust**. Then open Agent Neo from the Home Screen.

**Signing in:** tap **Log in with Tailscale** and sign in with the account your
desktop is on. The app joins your tailnet as `neo-agent-iphone` or
`neo-agent-mac`. If you turned on device approval, approve it in the admin
console. The app opens on your desktop's chat. "No desktop yet" means no device
tagged `tag:neo-agent` is online: check that the desktop is running
(`make start`) and that `make url` prints its address. If the web app works
but the apps say this, the desktop joined with another tag (the auth key's):
in the admin console, Machines → the desktop → ⋯ → Edit ACL tags, set
`tag:neo-agent`, and next time make the key with that tag.

### Notifications for the apps (optional)

The apps get a notification when a card needs you, when Action needed comes up,
when a chat task that ran
over a minute finishes, and when a scheduled run finds something. agentd sends
these to Apple directly with your own APNs key — there's no push relay and
nothing extra in AWS, the same as the browsers' Web Push. It's off until you
set up a key. Tap an approval notification to review the full card: the app
opens the chat at that card once it has caught up, or just opens the chat if
the desktop can't be reached in time. Web Settings → Notifications lists the
registered app devices and lets you remove them. Logging out in an app first
asks the desktop to stop notifying that device (for up to 5 seconds); if that
fails, the app says so, and you can remove the device in web Settings.

Notifications need the **Apple Developer Program** ($99 a year): a free account
can't create an APNs key or use the push entitlement. With that:

1. **Create an APNs key.** In your
   [Apple developer account](https://developer.apple.com/account) →
   **Certificates, Identifiers & Profiles → Keys → +**. Give it a name, tick
   **Apple Push Notifications service (APNs)**, Continue, then Register.
   **Download** the `.p8` file (you can only download it once). Note its **Key
   ID** (also in the file name, `AuthKey_XXXXXXXXXX.p8`) and your **Team ID**
   (top right of the portal, under your name).

2. **Give the key to your desktop:**

   ```sh
   make apns-key           # asks for the .p8 path, the Key ID and the Team ID
   make agentd-deploy      # writes the key to the desktop and restarts agentd
   ```

3. **Rebuild the apps with notifications on** (`APP_PUSH=1`), which adds the
   Push Notifications capability:

   ```sh
   APP_PUSH=1 make app-mac
   APP_PUSH=1 make app-device
   ```

   Export `APP_PUSH=1` to keep it on for the shell. (On a free Personal Team
   this step fails to sign — that's the capability the paid program unlocks.)

Open a signed-in app and allow notifications when it asks (the first time it
connects); the app registers itself with the desktop from then on. One APNs key
covers both apps, and `make app-device` / `make app-mac` build against Apple's
development servers, which the key covers.

To work on the apps in Xcode, run `make app-project` and open
`apps/apple/NeoAgent.xcodeproj`. Its schemes are NeoAgent (iPhone) and
NeoAgentMac.

## Updating

```sh
git pull
make agentd-deploy      # agentd (copies its database first; schema changes are additive)
make tailnet-deploy     # tailnet-proxy and the web app
make desktop            # OS hardening, the display stack, Chrome
make app-mac app-device # the apps, if you use them
```

To change or rotate a model key, paste the new one in the app (Settings →
Model keys): agentd checks it with the provider and uses it from the next
message, with no deploy. Picking a model from another provider asks for that
provider's key the same way. A key stored with `make model-key` reaches the
desktop at the next `make agentd-deploy`; one pasted in the app wins over it.

## Desktop backups

Set `enable_desktop_backups = true` in `terraform/personal/terraform.tfvars`
and run `make plan` and `make apply`. The default is off. When enabled,
Amazon Data Lifecycle Manager starts a daily snapshot around 03:00 UTC and
keeps the latest seven for the current desktop. EBS storage charges apply.
Snapshots contain the desktop's chat, memory, saved keys, and Chrome profile.
They use its existing KMS key and remain in the deployment's account and
Region. Keep that key available for recovery. Older snapshots can still
contain data deleted from the desktop. [EBS snapshot encryption](https://docs.aws.amazon.com/ebs/latest/userguide/ebs-creating-snapshot.html)

### Restore drill

1. In EC2 → Snapshots, choose a completed snapshot with the
   `NeoAgentBackup` tag for your deployment. Confirm the source volume and
   timestamp, and note the snapshot and KMS key IDs.
2. Create a temporary encrypted volume from that snapshot in the
   Availability Zone of a trusted recovery instance. Attach it as a data
   volume. Leave the production desktop and its root device untouched.
   [Create an EBS volume from a snapshot](https://docs.aws.amazon.com/ebs/latest/userguide/ebs-creating-volume.html)
3. On the recovery instance, use `lsblk -f` to identify the restored Linux
   root partition. For ext4, mount it with `mount -o ro,noload` to inspect
   files without replaying the journal on that volume. Copy
   `/var/lib/agentd/agentd.db` and its `-wal` companion, if available, from
   the mounted filesystem to an encrypted scratch directory with restricted
   access. Run `sqlite3 agentd.db 'PRAGMA quick_check;'` on the copy and
   expect `ok`. Verify that the expected memory rows and files are present.
4. Unmount the copy and detach the temporary volume. Remove the drill volume
   and scratch data after verifying the result. Inspect older snapshots
   manually after replacing the desktop or disabling backups. DLM stops
   pruning those snapshots. [DLM retention behavior](https://docs.aws.amazon.com/ebs/latest/userguide/snapshot-ami-policy.html)

## How it keeps things apart

On a home PC, some of this works differently: see
[Running it at home](#running-it-at-home-a-mini-pc).

- **Nothing comes in.** The desktop has no public IP and no inbound rules.
  tailnet-proxy dials out to Tailscale and SSM's agent dials out to AWS. Only
  devices on your tailnet reach the web app, and with `make tailscale-allow`,
  only the logins you list.
- **The model keys.** One pasted in the app goes over your tailnet to agentd,
  which keeps it in its own state directory (`/var/lib/agentd/model-keys`,
  0600); one stored with `make model-key` is a SecureString in SSM that
  Ansible reads on your machine and writes to `/etc/agentd/secrets.env`
  (root:agentd, 0640). Either way, on the desktop only agentd can read it, and
  no command the agent runs is ever given it. The desktop's own IAM role is denied the
  project's SSM parameters. Prompts go straight from agentd to the model provider (Anthropic or Together AI);
  there is no gateway in between. So anyone with root on the desktop can read
  the key, and that's you, over SSM. Your Apple APNs key, if you set up
  notifications for the apps, is handled the same way (same file, same SSM
  deny), and agentd signs its notifications to Apple with it.
- **The agent's shell** runs as `worker`, without sudo, each command in its own
  hardened systemd unit (no privilege escalation, private `/tmp`, memory, CPU,
  process and time limits). It reaches the internet only through Squid's
  allowlist (`agentd_shell_allowed_domains`, plus the sites you allow in
  Settings), with every request logged. It can't reach Chrome's DevTools, VNC,
  noVNC, the X display, the Chrome profile, or the instance's AWS
  credentials.
- **Outside content** (web pages, command output) reaches the model wrapped as
  untrusted. After the agent has read any, commands that could send data out
  wait for your OK.
- **Agents you make** keep their projects apart: each has its own Chrome
  profile, its own Linux user for commands (a home only it can read), and
  its own conversations, memory and keys in agentd. An agent's work is
  outside content to the main agent, and no agent answers a card: the main
  agent passes along only what a plan you approved names for that agent.
  They still share agentd, the screen, the proxy's allowlist and the shell's
  tools ([docs/project-agents.md](docs/project-agents.md) §12).
- **The API** listens on a Unix socket only tailnet-proxy can open, so the
  agent can't approve its own requests.
- **The disk** is encrypted with its own KMS key. Deleting the key makes the
  disk and its snapshots unreadable.

## Cost

Roughly, on demand in ca-central-1: the t3a.medium desktop (~$31/month), its
20 GB gp3 disk (~$2), the fck-nat t4g.nano with its public IPv4 address (~$7)
and the KMS key ($1). That's about **$40/month** while it runs, plus what you
spend on the model (Claude Opus 4.6 is $5/$25 per million tokens in/out, Opus
5.5 $4/$20, less for cached input). In the app, Settings → Effort sets how hard
an Opus model works on each step: lower is faster and costs less. Settings →
Checkpoints on long tasks (off until you turn it on) has the agent write notes
when a task gets long and leaves the earlier pages and output out of what
every step re-reads, which matters most on Together's models. `make stop`
brings the desktop's part to just its disk.
Unlimited CPU credits (`cpu_credits`) can add to it under sustained load.

## Developing

```sh
make agentd-test    # fmt, clippy, unit tests
make tailnet-test   # go vet and tests for tailnet-proxy and package door
make web-test       # the web app's chat rules, Markdown and key detector
make web-dev        # the whole thing on this machine, with a scripted model: http://127.0.0.1:8088/
make web-smoke      # with web-dev running: clicks through it in headless Chrome
make agentd-evals   # memory evals against Together (cents per scenario)
make lint           # Terraform fmt and validate, playbook syntax
make app-test       # the apps' shared code (DesktopKit): the chat rules, decoding, Markdown
make app-sim        # compile the iPhone app for the Simulator (no signing)
```

`make web-dev` runs agentd with a fake model (`apps/web/dev/fake_llm.py`) and
`devdoor`. devdoor is a local stand-in for tailnet-proxy that signs every
request in as `you@example.com`, so it's for this machine only and never
deployed.

The apps can use it too, without Tailscale. A Debug build launched with
`CHAT_PREVIEW_URL` talks to that address directly. In the Simulator, after
`make app-sim` and with `make web-dev` running:

```sh
xcrun simctl boot "iPhone 17 Pro"
xcrun simctl install booted apps/apple/build/sim/Build/Products/Debug-iphonesimulator/NeoAgent.app
SIMCTL_CHILD_CHAT_PREVIEW_URL=http://127.0.0.1:8088 \
  xcrun simctl launch booted dev.neoagent.app.aaaaaaaaaa
```

Add `SIMCTL_CHILD_PREVIEW_SCREEN=memory` (or `settings`, `schedules`, `keys`)
to open that screen instead. The bundle ID is `make app-sim`'s placeholder;
it's yours if `APPLE_TEAM_ID` is set.

## Teardown

```sh
make destroy
```

Run it without `PLATFORM=home`. The state bucket stays (`prevent_destroy`);
delete it in the S3 console if you want it gone. Then delete the SSM
parameters under `/neo-agent/personal/`:

```sh
aws ssm get-parameters-by-path --path /neo-agent/personal --recursive --query 'Parameters[].Name' --output text \
  | xargs -n 10 aws ssm delete-parameters --names
```

and remove the desktop (`neo-agent`) in Tailscale's admin console. Remove the
apps' devices too (`neo-agent-iphone`, `neo-agent-mac`), unless you keep
using them with a home desktop.

A home desktop has nothing in AWS: `PLATFORM=home make stop` powers it off.
To retire it, remove `neo-agent-home` in Tailscale's admin console, and its
secrets from your Keychain (`security delete-generic-password -a neo-agent -s
/neo-agent/home/<name>`, for each of `tailscale/auth_key`, `llm/...`,
`console_password`).

## Notes

- [docs/architecture.md](docs/architecture.md) covers how it all fits
  together in detail; [docs/memory-v2.md](docs/memory-v2.md) covers the
  agent's memory.
- [docs/project-agents.md](docs/project-agents.md) is the plan for agents (2026-11-29, not
  built yet): an agent for each project, with its own Chrome, memory and
  Linux user, overseen by the main agent.
- Ansible `become` uses classic sudo (`sudo.ws`). Ubuntu 26.04's default
  `sudo-rs` swallows the SSM connection plugin's end-of-command marker, so
  every privileged task would hang until timeout.
- The Makefile writes `ansible/inventory/aws_ec2.yml` from
  `aws_ec2.yml.tmpl` with your region and `ENV`, since the EC2 inventory plugin
  can't read them from the environment. On macOS it also runs Ansible with
  `no_proxy='*'`. Without that, forked workers segfault in the system proxy
  lookup.
- Each playbook run starts with two warnings: "The 'tags' host variable is
  deprecated" and "Found variable using reserved name 'tags'". They're
  harmless. The EC2 inventory plugin (amazon.aws 11.x) sets `tags` alongside
  `ec2_tags`, which is what this project uses, until it drops `tags`.
- The VNC password is off and noVNC listens on 127.0.0.1 only. You reach the
  desktop through tailnet-proxy (your tailnet) or SSM port forwarding.
- The desktop is x86_64 by default, because many Linux desktop apps ship only
  for it.
