# gravitee-kind -- Gravitee APIM, AM and AE on a local kind cluster, behind
# Istio, deployed by Argo CD from this repo.
#
#   make up                          cluster + Argo CD + everything, then verify
#   make up DOMAIN=gravitee.test     the same, under your own domain (dnsmasq)
#   make license LICENSE_FILE=...    install a Gravitee licence (needed for AE)
#   make help                        every target

SHELL        := /usr/bin/env bash
CLUSTER      := gravitee
CONTEXT      := kind-$(CLUSTER)
KUBECTL      := kubectl --context $(CONTEXT)
REPO_URL     := https://github.com/c5haw/gravitee-kind.git

# Every hostname is <name>.$(DOMAIN). Given on the command line, it is passed to
# Argo CD by `make bootstrap` and remembered in .domain for later targets.
# Only a command-line value counts: a DOMAIN in your shell's environment is
# ignored, because the name is too common to trust.
ifneq ($(origin DOMAIN),command line)
DOMAIN := $(or $(shell cat .domain 2>/dev/null),localhost)
endif

.DEFAULT_GOAL := help

.PHONY: help
help: ## list targets
	@grep -hE '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-16s %s\n", $$1, $$2}'

.PHONY: up
up: cluster argocd bootstrap dns wait ## everything: cluster, Argo CD, platform, Gravitee, DNS, smoke tests

.PHONY: preflight
preflight:
	@for t in docker kind kubectl curl; do command -v $$t >/dev/null || { echo "missing: $$t"; exit 1; }; done
	@docker info >/dev/null 2>&1 || { echo "docker is not running"; exit 1; }

.PHONY: cluster
cluster: preflight ## 1. create the kind cluster (idempotent)
	@if kind get clusters 2>/dev/null | grep -qx $(CLUSTER); then \
	  echo "cluster '$(CLUSTER)' already exists -- leaving it alone"; \
	else \
	  kind create cluster --config kind/cluster.yaml; \
	fi
	@kubectl config use-context $(CONTEXT) >/dev/null
	@echo "context: $(CONTEXT)"

.PHONY: argocd
argocd: ## 2a. install Argo CD into the cluster
	$(KUBECTL) apply --server-side --force-conflicts -k argocd/install
	$(KUBECTL) -n argocd rollout status deploy/argocd-server --timeout=600s
	$(KUBECTL) -n argocd rollout status deploy/argocd-repo-server --timeout=600s

.PHONY: bootstrap
bootstrap: ## 2b. hand the cluster to Argo CD (the root Application), under DOMAIN
	@scripts/dns.sh valid $(DOMAIN)
	sed 's/^\( *domain:\) .*/\1 $(DOMAIN)/' argocd/root.yaml | $(KUBECTL) apply -f -
	@echo $(DOMAIN) > .domain
	@echo "domain: $(DOMAIN)    watch: kubectl -n argocd get applications -w"

.PHONY: license
license: ## install a Gravitee licence: make license LICENSE_FILE=/path/to/license.key
	@test -n "$(LICENSE_FILE)" || { echo "usage: make license LICENSE_FILE=/path/to/license.key"; exit 1; }
	@test -f "$(LICENSE_FILE)" || { echo "not found: $(LICENSE_FILE)"; exit 1; }
	$(KUBECTL) create namespace gravitee --dry-run=client -o yaml | $(KUBECTL) apply -f -
	$(KUBECTL) -n gravitee create secret generic gravitee-license \
	  --from-file=license.key="$(LICENSE_FILE)" --dry-run=client -o yaml | $(KUBECTL) apply -f -
	@# Pods read the licence at startup; restart any that are already running.
	-$(KUBECTL) -n gravitee rollout restart deploy -l 'app.kubernetes.io/instance in (apim,am,ae)'

.PHONY: wait
wait: ## wait for every Application to be Synced/Healthy, then smoke-test
	@kubectl config use-context $(CONTEXT) >/dev/null
	@DOMAIN=$(DOMAIN) scripts/wait.sh

.PHONY: dns
dns: ## resolve *.DOMAIN to 127.0.0.1 (dnsmasq on macOS, /etc/hosts on Linux; sudo)
	@scripts/dns.sh set $(DOMAIN)

.PHONY: dns-unset
dns-unset: ## undo `make dns`
	@scripts/dns.sh unset $(DOMAIN)

.PHONY: dns-status
dns-status: ## what is configured for DOMAIN, and what resolves
	@scripts/dns.sh status $(DOMAIN)

.PHONY: status
status: ## Argo CD Applications and Gravitee pods
	$(KUBECTL) -n argocd get applications
	$(KUBECTL) -n gravitee get pods

.PHONY: ping
ping: ## 3. north-south smoke test, direct and through the APIM gateway
	curl -fsS http://ping.$(DOMAIN)/ && echo
	curl -fsS http://gateway.$(DOMAIN)/ping && echo

.PHONY: urls
urls: ## where everything is, and the default logins
	@printf '  %-14s %-36s %s\n' \
	  "Argo CD"      "http://argocd.$(DOMAIN)/"         "admin / make argocd-password" \
	  "APIM console" "http://apim.$(DOMAIN)/console/"   "admin / admin" \
	  "APIM portal"  "http://apim.$(DOMAIN)/portal-ui/" "new portal; classic at /portal-ui/classic/" \
	  "APIM gateway" "http://gateway.$(DOMAIN)/"        "try /ping" \
	  "AM console"   "http://am.$(DOMAIN)/"             "admin / adminadmin" \
	  "AM gateway"   "http://auth.$(DOMAIN)/"           "" \
	  "ping"         "http://ping.$(DOMAIN)/"           ""

.PHONY: argocd-password
argocd-password: ## print Argo CD's initial admin password
	@$(KUBECTL) -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo

.PHONY: validate
validate: ## render every layer and chart locally (needs kustomize and helm)
	@set -e; for d in platform gravitee/data gravitee/apis argocd/install; do \
	  kustomize build --enable-helm $$d >/dev/null && echo "  ok  $$d"; done
	@set -e; for c in argocd/apps routes; do for d in localhost gravitee.test; do \
	  helm template x $$c --set domain=$$d >/dev/null && echo "  ok  $$c (domain $$d)"; done; done
	@# Chart versions come from the Applications, so they are pinned in one place.
	@set -e; for n in apim am ae; do \
	  v=$$(awk '/chart:/ { c = 1 } c && /targetRevision:/ { print $$2; exit }' argocd/apps/templates/$$n.yaml); \
	  helm template $$n $$n --repo https://helm.gravitee.io --version $$v -n gravitee \
	    -f gravitee/values/$$n.yaml >/dev/null && echo "  ok  $$n $$v"; done

.PHONY: fork
fork: ## point Argo CD at your fork: make fork REPO=https://github.com/you/gravitee-kind.git
	@test -n "$(REPO)" || { echo "usage: make fork REPO=https://github.com/<you>/gravitee-kind.git"; exit 1; }
	@grep -rl '$(REPO_URL)' argocd | xargs sed -i.orig 's#$(REPO_URL)#$(REPO)#g'
	@sed -i.orig 's#^REPO_URL .*#REPO_URL     := $(REPO)#' Makefile
	@echo "repoURL is now $(REPO). Delete the *.orig backups, commit and push, then 'make bootstrap'."

.PHONY: down
down: ## delete the cluster (DNS settings stay: make dns-unset)
	kind delete cluster --name $(CLUSTER)
