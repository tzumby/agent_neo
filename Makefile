AWS_PROFILE ?= default
AWS_REGION  ?= ca-central-1
# Where the desktop runs: aws (EC2, through Terraform and SSM) or home (a
# machine of yours on your LAN, over SSH: README, Running it at home).
PLATFORM    ?= aws
IS_HOME     := $(filter home,$(PLATFORM))
$(if $(filter aws home,$(PLATFORM)),,$(error PLATFORM is aws or home, not $(PLATFORM)))
# A home desktop's address, your account on it and its SSH host key:
# SSH_HOST, SSH_USER, HOME_HOST_KEY (scripts/home-box.py writes it).
-include $(CURDIR)/home.mk
ifeq ($(PLATFORM),home)
# Its secrets' names (/neo-agent/home/... in your Keychain), and its name on
# your tailnet: https://neo-agent-home.<tailnet>.ts.net.
ENV          ?= home
TAILNET_NAME ?= neo-agent-home
endif
# This deployment's name: in resource names, tags, SSM paths
# (/neo-agent/<env>/...) and the state bucket. A second deployment in the
# same account needs its own (ENV=other).
ENV         ?= personal
# The desktop's architecture (Terraform: desktop_arch): amd64 or arm64.
DESKTOP_ARCH ?= amd64
DESKTOP_RUST_TARGET = $(if $(filter arm64,$(DESKTOP_ARCH)),aarch64,x86_64)-unknown-linux-musl
export AWS_PROFILE AWS_REGION
# Terraform reads these as var.region and var.env.
export TF_VAR_region := $(AWS_REGION)
export TF_VAR_env    := $(ENV)

TF_BOOTSTRAP := terraform -chdir=$(CURDIR)/terraform/bootstrap
TF           := terraform -chdir=$(CURDIR)/terraform/personal
# The secrets' names: SSM parameters, or Keychain items for a home desktop.
SECRET_PREFIX := /neo-agent/$(ENV)
SECRET_STORE  := $(if $(IS_HOME),--store keychain)

INSTANCE   = $(shell $(TF) output -raw desktop_instance_id 2>/dev/null)
SSM_BUCKET = $(shell $(TF) output -raw ssm_transfer_bucket)

# A home desktop over SSH, and the checks its targets start with.
HOME_TARGET = $(SSH_USER)@$(SSH_HOST)
need_home = $(if $(and $(SSH_HOST),$(SSH_USER)),,$(error No home desktop recorded: make home-usb then make home-find, or make home-init SSH_HOST=<address> SSH_USER=<you>))
need_platform_home = $(if $(IS_HOME),,$(error make $@ is for a home desktop: export PLATFORM=home first))
aws_only = $(if $(IS_HOME),$(error make $@ is for the EC2 desktop: unset PLATFORM (or PLATFORM=aws)))

.DEFAULT_GOAL := help
.PHONY: help preflight bootstrap init plan apply destroy fmt lint galaxy inventory deploy desktop screenshot \
  home-usb home-find home-init home-bootstrap \
  model-key tailscale-key tailscale-allow apns-key agentd-test helper-test agentd-build agentd-deploy agentd-evals agentd-reset agentd-logs agentd-telemetry \
  tailnet-test tailnet-build tailnet-deploy url web-test web-dev web-smoke \
  app-tailscalekit app-project app-test app-sim app-device app-mac stop start cdp viewer shell

help: ## Show targets
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-15s %s\n", $$1, $$2}'

# --- Terraform ---------------------------------------------------------------

# AWS_PROFILE_ORIGIN tells it whether AWS_PROFILE is yours or the default above.
preflight: inventory ## Check the deployment can go ahead (read-only): the AWS account (permissions, SCPs, quota), or the home desktop
ifeq ($(PLATFORM),home)
	@ssh -o BatchMode=yes -o ConnectTimeout=8 $(HOME_TARGET) true || { echo "Can't log in to $(HOME_TARGET) with your SSH key. Is it on? make home-find finds a desktop made with make home-usb again; one you installed yourself needs make home-bootstrap."; exit 1; }
	$(ANSIBLE_PLAYBOOK) playbooks/home-preflight.yml $(ANSIBLE_ARGS)
else
	AWS_PROFILE_ORIGIN=$(origin AWS_PROFILE) scripts/preflight.py $(ENV)
endif

bootstrap: ## Create the S3 state bucket (one time; its own state stays local, in terraform/bootstrap)
	$(aws_only)
	$(TF_BOOTSTRAP) init
	$(TF_BOOTSTRAP) workspace select -or-create $(ENV)
	$(TF_BOOTSTRAP) apply

# The bootstrap stack's providers first: init reads the bucket's name from its
# outputs, which fail (and leave the name empty) when the lock file asks for a
# provider version that isn't installed yet.
init: ## terraform init against the state bucket
	$(aws_only)
	$(TF_BOOTSTRAP) init -input=false >/dev/null
	$(TF) init -reconfigure -backend-config="bucket=$$(TF_WORKSPACE=$(ENV) $(TF_BOOTSTRAP) output -raw state_bucket)" -backend-config="region=$(AWS_REGION)"

plan: ## terraform plan, saved to tfplan
	$(aws_only)
	$(TF) plan -out=tfplan

apply: ## Apply the saved tfplan
	$(aws_only)
	$(TF) apply tfplan

destroy: ## terraform destroy (the state bucket stays: prevent_destroy)
	$(aws_only)
	$(TF) destroy

fmt: ## Format Terraform code
	terraform fmt -recursive terraform

lint: inventory ## Check formatting, validate Terraform, syntax-check playbooks
	terraform fmt -check -recursive terraform
	$(TF) validate
	cd ansible && ansible-playbook --syntax-check playbooks/desktops.yml playbooks/screenshot.yml playbooks/tailnet-proxy.yml playbooks/agentd.yml \
	  playbooks/home-bootstrap.yml playbooks/home-preflight.yml

# --- Keys (SSM, or a home desktop's Keychain; prompted, never echoed) ----------

model-key: ## Optional: store a model key in SSM (Anthropic's, or PROVIDER=together); else paste it in the app
	scripts/put-secret.py $(SECRET_STORE) $(SECRET_PREFIX)/llm/$(if $(filter together,$(PROVIDER)),together,anthropic)_api_key

tailscale-key: ## Store a Tailscale auth key (tagged tag:neo-agent) in SSM, or the Keychain (PLATFORM=home)
	scripts/put-secret.py $(SECRET_STORE) $(SECRET_PREFIX)/tailscale/auth_key

tailscale-allow: ## Optional: only these Tailscale logins get in (comma-separated), then make tailnet-deploy
	scripts/put-secret.py $(SECRET_STORE) $(SECRET_PREFIX)/tailscale/allowed_logins

apns-key: ## Optional: store your Apple APNs key for the apps' notifications in SSM, then make agentd-deploy
	scripts/put-apns-key.py $(SECRET_STORE) $(SECRET_PREFIX)/apns

# --- Ansible -----------------------------------------------------------------

# On macOS, forked Ansible workers segfault when botocore looks up the system
# proxy settings (_scproxy). no_proxy='*' skips that lookup.
ANSIBLE_PLAYBOOK := cd ansible && no_proxy='*' OBJC_DISABLE_INITIALIZE_FORK_SAFETY=YES ansible-playbook
# A home desktop's inventory (written by the inventory target), or the S3
# bucket the EC2 desktop's SSM connection moves files through.
ANSIBLE_ARGS      = $(if $(IS_HOME),-i inventory/home.yml,-e ansible_aws_ssm_bucket_name=$(SSM_BUCKET))

galaxy: ## Install the Ansible collections
	cd ansible && ansible-galaxy collection install -r requirements.yml

# The EC2 inventory plugin can't read the region or env from the environment;
# a home desktop's inventory comes from home.mk.
inventory:
ifeq ($(PLATFORM),home)
	$(need_home)
	@sed -e 's/@SSH_HOST@/$(SSH_HOST)/' -e 's/@SSH_USER@/$(SSH_USER)/' -e 's/@ENV@/$(ENV)/' \
	  -e 's/@TAILNET_NAME@/$(TAILNET_NAME)/' ansible/inventory/home.yml.tmpl > ansible/inventory/home.yml
else
	@sed -e 's/@REGION@/$(AWS_REGION)/' -e 's/@ENV@/$(ENV)/' ansible/inventory/aws_ec2.yml.tmpl > ansible/inventory/aws_ec2.yml
endif

# --- A home desktop (PLATFORM=home; README, Running it at home) ----------------

home-usb: ## Build a hands-off installer for a home desktop (no screen needed): ISO=<Ubuntu Server 26.04 ISO>
	$(need_platform_home)
	$(if $(ISO),,$(error Give the Ubuntu Server 26.04 ISO: make home-usb ISO=~/Downloads/ubuntu-26.04.1-live-server-amd64.iso))
	scripts/home-box.py usb --iso "$(ISO)" --name $(TAILNET_NAME) --env $(ENV) $(if $(SSH_USER),--user $(SSH_USER)) \
	  $(if $(SSH_KEY),--ssh-key "$(SSH_KEY)") $(if $(SSID),--ssid "$(SSID)")

home-find: ## Find the home desktop on your LAN by its host key, and record its address (SUBNET=192.168.1.0/24)
	$(need_platform_home)
	scripts/home-box.py find $(if $(SUBNET),--subnet $(SUBNET))

home-init: ## Record a home desktop you installed yourself: SSH_HOST=<address> SSH_USER=<you>
	$(need_platform_home)
	$(need_home)
	scripts/home-box.py init --host $(SSH_HOST) --user $(SSH_USER)

home-bootstrap: inventory ## Once, for a home desktop you installed yourself: your SSH key, passwordless sudo, no SSH passwords
	$(need_platform_home)
	ssh-copy-id $(HOME_TARGET)
	$(ANSIBLE_PLAYBOOK) playbooks/home-bootstrap.yml $(ANSIBLE_ARGS) --ask-become-pass \
	  -e '{"ansible_ssh_common_args": "-o PreferredAuthentications=publickey"}'

deploy: desktop agentd-deploy tailnet-deploy ## Everything on the desktop, in order: desktop, agentd, tailnet-proxy

desktop: inventory ## The desktop itself: hardening, X, XFCE, Chrome, VNC (TAGS=chrome_policy for just Chrome's policy)
	$(ANSIBLE_PLAYBOOK) playbooks/desktops.yml $(if $(TAGS),--tags $(TAGS)) $(ANSIBLE_ARGS)

screenshot: inventory ## Download a screenshot of the desktop to screenshots/
	$(ANSIBLE_PLAYBOOK) playbooks/screenshot.yml $(ANSIBLE_ARGS)

# --- agentd ------------------------------------------------------------------

agentd-test: ## Format check, clippy and unit tests for agentd
	cd services/agentd && cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test

helper-test: ## Unit tests for the desktop's privileged worker and proxy helper, and the home desktop's rules and installer (python, uv)
	uv run -q --with jinja2 --with pyyaml --with passlib==1.7.4 --with ansible-core==2.21.5 python -I -m unittest discover -s ansible/tests

agentd-build: ## Build agentd for the desktop (static linux binary for DESKTOP_ARCH)
	cd services/agentd && cargo zigbuild --release --target $(DESKTOP_RUST_TARGET)

agentd-deploy: agentd-build inventory ## Install agentd on the desktop
	$(ANSIBLE_PLAYBOOK) playbooks/agentd.yml $(ANSIBLE_ARGS)

agentd-logs: ## Show agentd's recent log
ifeq ($(PLATFORM),home)
	$(need_home)
	ssh -t $(HOME_TARGET) sudo journalctl -u agentd -n 50 --no-pager
else
	aws ssm start-session --target $(INSTANCE) --document-name AWS-StartInteractiveCommand \
	  --parameters '{"command":["sudo journalctl -u agentd -n 50 --no-pager"]}'
endif

# The desktop the reset and telemetry scripts reach: the EC2 instance (SSM),
# or a home desktop (SSH).
DESKTOP = $(if $(IS_HOME),$(HOME_TARGET),$(INSTANCE))

agentd-reset: ## Wipe the agent clean: chat, memories, schedules, keys, and Chrome's profile (asks first): FILES=1 AGENTS=1 KEEP_COPY=1 RESTORE=1 DRY_RUN=1
	$(if $(IS_HOME),$(need_home))
	scripts/agentd-reset.py $(DESKTOP) $(if $(IS_HOME),--name $(TAILNET_NAME)) $(if $(FILES),--files) $(if $(AGENTS),--agents) \
	  $(if $(KEEP_COPY),--keep-copy) \
	  $(if $(RESTORE),--restore) $(if $(DRY_RUN),--dry-run)

agentd-telemetry: ## Where the model tokens go, per task (DAYS=7); one task call by call (TASK=id); all rows to a file (EXPORT=file.json)
	$(if $(IS_HOME),$(need_home))
	scripts/agentd-telemetry.py $(DESKTOP) --days $(or $(DAYS),7) $(if $(TASK),--task $(TASK)) $(if $(EXPORT),--export $(EXPORT))

# The key the evals' provider needs, from the environment, SSM or a home
# desktop's Keychain (Bedrock's is made from your AWS credentials by the runner).
EVAL_KEY_NAME = $(if $(filter anthropic,$(PROVIDER)),ANTHROPIC_API_KEY,TOGETHER_API_KEY)
EVAL_KEY_PARAM = $(SECRET_PREFIX)/llm/$(if $(filter anthropic,$(PROVIDER)),anthropic,together)_api_key
EVAL_KEY_READ = $(if $(IS_HOME),security find-generic-password -a neo-agent -s $(EVAL_KEY_PARAM) -w,aws ssm get-parameter \
  --name $(EVAL_KEY_PARAM) --with-decryption --query Parameter.Value --output text)

agentd-evals: ## Evals on this machine against the model (cents per scenario): MEMORY_V2=on|off SCENARIO=name MODEL=id PROVIDER=together|bedrock|anthropic SET=KEY=VALUE KEEP=1
	cd services/agentd && cargo build --quiet
	$(if $(filter bedrock,$(PROVIDER)),,$(EVAL_KEY_NAME)="$${$(EVAL_KEY_NAME):-$$($(EVAL_KEY_READ))}") \
	  services/agentd/evals/run.py --agentd services/agentd/target/debug/agentd \
	  --memory-v2 $(or $(MEMORY_V2),off) $(if $(SCENARIO),--scenario $(SCENARIO)) $(if $(MODEL),--model $(MODEL)) \
	  $(if $(PROVIDER),--provider $(PROVIDER)) $(if $(BEDROCK_REGION),--region $(BEDROCK_REGION)) \
	  $(foreach setting,$(SET),--set $(setting)) $(if $(KEEP),--keep)

# --- tailnet-proxy and the web app -------------------------------------------

tailnet-test: ## Vet and test tailnet-proxy (and package door)
	cd services/tailnet-proxy && go vet ./... && go test ./...

tailnet-build: ## Build tailnet-proxy (tsnet) for the desktop (linux, DESKTOP_ARCH)
	cd services/tailnet-proxy && CGO_ENABLED=0 GOOS=linux GOARCH=$(DESKTOP_ARCH) \
	  go build -trimpath -ldflags "-s -w" -o build/tailnet-proxy-linux-$(DESKTOP_ARCH) .

tailnet-deploy: tailnet-build inventory ## Put the desktop on your tailnet: the web app, agent API, noVNC, VNC (deploy agentd first; needs make tailscale-key)
	$(ANSIBLE_PLAYBOOK) playbooks/tailnet-proxy.yml $(ANSIBLE_ARGS)

url: inventory ## Show the web app's address on your tailnet (https://<name>.<tailnet>.ts.net)
	$(ANSIBLE_PLAYBOOK) playbooks/tailnet-proxy.yml --tags url $(ANSIBLE_ARGS)

web-test: ## Unit tests for the web app's chat rules, Markdown and key detector (node)
	node --test apps/web/test/*.test.mjs

web-dev: ## The web app on this machine, end to end: agentd with a scripted model, served by devdoor (http://127.0.0.1:8088/)
	apps/web/dev/run.sh

web-smoke: ## Click through the web app in headless Chrome (with make web-dev running)
	uv run -q --with websockets apps/web/dev/smoke.py $(or $(OUT),/tmp)

# --- The iPhone and Mac apps (apps/apple) ------------------------------------

# Your Apple developer team (10 letters and digits); apps/apple/scripts/project.sh
# lists the ones this Mac can sign for. APP_BUNDLE_ID is optional. APP_PUSH=1
# turns on notifications (needs the paid Apple Developer Program; off by default
# so the apps build on a free account).
export APPLE_TEAM_ID APP_BUNDLE_ID APP_PUSH

app-tailscalekit: ## Once: build TailscaleKit, the apps' own Tailscale node (Go + Xcode, a few minutes)
	apps/apple/scripts/build-tailscalekit.sh

app-project: ## Generate apps/apple/NeoAgent.xcodeproj for Xcode, signed by your team (APPLE_TEAM_ID)
	apps/apple/scripts/project.sh

app-test: ## Unit tests for the apps' shared code (DesktopKit, on this Mac)
	cd apps/apple/DesktopKit && swift test

# A compile check: any team ID will do, nothing is signed.
app-sim: ## Build the iPhone app for the Simulator (no signing)
	APPLE_TEAM_ID=$(or $(APPLE_TEAM_ID),AAAAAAAAAA) apps/apple/scripts/project.sh
	cd apps/apple && xcodebuild -project NeoAgent.xcodeproj -scheme NeoAgent \
	  -destination 'generic/platform=iOS Simulator' -derivedDataPath build/sim CODE_SIGNING_ALLOWED=NO build -quiet

app-device: ## Build, install and open the iPhone app on your iPhone (cable, unlocked; APPLE_TEAM_ID)
	apps/apple/scripts/run-on-device.sh

app-mac: ## Build the Mac app, install it in /Applications and open it (APPLE_TEAM_ID)
	apps/apple/scripts/run-on-mac.sh

# --- Power -------------------------------------------------------------------

stop: ## Stop the desktop to save money (its disk stays; schedules don't run while it's off); a home desktop powers off
ifeq ($(PLATFORM),home)
	$(need_home)
	ssh $(HOME_TARGET) sudo systemctl poweroff || true
else
	aws ec2 stop-instances --instance-ids $(INSTANCE) --query 'StoppingInstances[0].CurrentState.Name' --output text
endif

start: ## Start the desktop again (back on your tailnet in a minute or two)
ifeq ($(PLATFORM),home)
	@echo "Press the mini PC's power button: it can't be woken over WiFi. It's back on your tailnet in a couple of minutes."
else
	aws ec2 start-instances --instance-ids $(INSTANCE) --query 'StartingInstances[0].CurrentState.Name' --output text
endif

# --- Access (SSM, or SSH for a home desktop) -----------------------------------

cdp: ## Forward Chrome's debugging port to localhost:9222 (full control of the logged-in browser while open)
ifeq ($(PLATFORM),home)
	$(need_home)
	@echo "Chrome's DevTools on localhost:9222 until you press Ctrl+C."
	ssh -N -L 9222:127.0.0.1:9222 $(HOME_TARGET)
else
	aws ssm start-session --target $(INSTANCE) --document-name AWS-StartPortForwardingSession \
	  --parameters '{"portNumber":["9222"],"localPortNumber":["9222"]}'
endif

viewer: ## Forward noVNC to http://localhost:6080/vnc.html
ifeq ($(PLATFORM),home)
	$(need_home)
	@echo "The desktop at http://localhost:6080/vnc.html until you press Ctrl+C."
	ssh -N -L 6080:127.0.0.1:6080 $(HOME_TARGET)
else
	aws ssm start-session --target $(INSTANCE) --document-name AWS-StartPortForwardingSession \
	  --parameters '{"portNumber":["6080"],"localPortNumber":["6080"]}'
endif

shell: ## Open a shell on the desktop over SSM (SSH for a home desktop)
ifeq ($(PLATFORM),home)
	$(need_home)
	ssh -t $(HOME_TARGET)
else
	aws ssm start-session --target $(INSTANCE)
endif
