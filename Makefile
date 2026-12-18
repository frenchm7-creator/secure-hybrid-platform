SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

TF_DIR      := terraform/envs/dev
K8S_SCHEMAS := -schema-location default -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
CLUSTER     := shp
ENGINE      ?= docker

.PHONY: help
help: ## Show targets
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN{FS=":.*?## "}{printf "  \033[36m%-18s\033[0m %s\n", $$1, $$2}'

# ---------------------------------------------------------------- quality ---
.PHONY: lint
lint: lint-yaml lint-tf lint-ansible lint-k8s lint-sh lint-py ## Run every linter

.PHONY: lint-yaml
lint-yaml:
	yamllint -s .

.PHONY: lint-tf
lint-tf:
	terraform fmt -check -recursive terraform

.PHONY: lint-ansible
lint-ansible:
	cd ansible && ansible-galaxy collection install -r requirements.yml -p collections
	cd ansible && ansible-playbook --syntax-check -i inventory/hosts.example.yml site.yml
	cd ansible && ansible-lint site.yml roles

.PHONY: lint-k8s
lint-k8s:
	for o in aws local; do kustomize build kubernetes/overlays/$$o | kubeconform -strict -summary $(K8S_SCHEMAS) -; done

.PHONY: lint-sh
lint-sh:
	shellcheck -x scripts/*.sh lab/*.sh

.PHONY: lint-py
lint-py:
	cd services && ruff check . && ruff format --check .

.PHONY: test
test: ## Unit tests for the services
	cd services && python -m pytest

# -------------------------------------------------------------- terraform ---
.PHONY: tf-init tf-plan tf-apply
tf-init: ## terraform init (needs backend.hcl)
	cd $(TF_DIR) && terraform init -backend-config=backend.hcl
tf-plan: ## terraform plan
	cd $(TF_DIR) && terraform plan -out=tfplan
tf-apply: ## terraform apply the saved plan
	cd $(TF_DIR) && terraform apply tfplan

# ---------------------------------------------------------------- ansible ---
.PHONY: ansible-check ansible-apply
ansible-check: ## Dry-run the on-prem playbook (diff mode)
	cd ansible && ansible-playbook site.yml --check --diff --ask-vault-pass
ansible-apply: ## Apply the on-prem playbook
	cd ansible && ansible-playbook site.yml --ask-vault-pass

# ------------------------------------------------------------------ local ---
.PHONY: images local-up local-down smoke proof hosts
images: ## Build service images
	cd services && $(ENGINE) build -f orders/Containerfile -t localhost/shp/orders:dev .
	cd services && $(ENGINE) build -f inventory/Containerfile -t localhost/shp/inventory:dev .

local-up: ## k3d cluster + full cloud stack on your laptop (~15 min)
	./scripts/preflight.sh
	$(MAKE) images
	k3d cluster create --config local/k3d.yaml
	k3d image import localhost/shp/orders:dev localhost/shp/inventory:dev -c $(CLUSTER)
	MODE=local ./scripts/bootstrap.sh

smoke: ## End-to-end checks against the local stack
	./scripts/smoke-test.sh

proof: ## Save evidence that it runs (pods, Vault, smoke test) to proof/
	./scripts/proof.sh

hosts: ## Add *.platform.internal to /etc/hosts (asks for sudo) so the browser can open Grafana
	@grep -q 'grafana.platform.internal' /etc/hosts && echo "/etc/hosts already has the entries" || \
	  echo '127.0.0.1 sso.platform.internal api.platform.internal grafana.platform.internal vault.platform.internal' | sudo tee -a /etc/hosts

local-down: ## Delete the k3d cluster
	k3d cluster delete $(CLUSTER)

# ---------------------------------------------------------- on-prem VM lab ---
# Run `make local-up` first: the VMs ship telemetry to the k3d stack and trust its CA.
.PHONY: lab-up lab-provision lab-vpn lab-down
lab-up: ## Start the on-prem VMs (FreeIPA, RADIUS/OpenVPN) with Vagrant
	cd lab && vagrant up
	cd lab && vagrant ssh-config > .ssh-config

lab-provision: ## Configure the VMs with the production Ansible roles + seed users
	cd ansible && ansible-galaxy collection install -r requirements.yml -p collections
	cd ansible && ansible-playbook -i ../lab/inventory.yml \
	  -e @../lab/lab-vars.yml -e @../lab/lab-secrets.yml \
	  -e vault_telemetry_password="$$(cat ../.secrets/telemetry-password 2>/dev/null || echo lab-telemetry)" \
	  site.yml
	./lab/seed-users.sh

lab-vpn: ## Write lab/.client/lab.ovpn for connecting your laptop to the lab VPN
	./lab/make-client-ovpn.sh

lab-down: ## Destroy the lab VMs
	cd lab && vagrant destroy -f

# ------------------------------------------------------------------- demo ---
.PHONY: demo-traffic
demo-traffic: ## Generate API traffic for 10 minutes (fills the SLO panels)
	./scripts/demo-traffic.sh 600

# -------------------------------------------------------------------- aws ---
.PHONY: aws-bootstrap
aws-bootstrap: ## Install the stack onto EKS (see docs/runbook.md for env vars)
	MODE=aws ./scripts/bootstrap.sh
