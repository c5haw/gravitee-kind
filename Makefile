# gravitee-kind -- Gravitee APIM, AM and AE on a local kind cluster, behind
# Istio, deployed by Argo CD from this repo.
#
#   make up                          cluster + Argo CD + everything, then verify
#   make license LICENSE_FILE=...    install a Gravitee licence (needed for AE)
#   make help                        every target

SHELL        := /usr/bin/env bash
CLUSTER      := gravitee
CONTEXT      := kind-$(CLUSTER)
KUBECTL      := kubectl --context $(CONTEXT)
REPO_URL     := https://github.com/c5haw/gravitee-kind.git

.DEFAULT_GOAL := help

.PHONY: help
help: ## list targets
	@grep -hE '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-16s %s\n", $$1, $$2}'

.PHONY: up
up: cluster argocd bootstrap wait ## everything: cluster, Argo CD, platform, Gravitee, smoke tests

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
bootstrap: ## 2b. hand the cluster to Argo CD (the root Application)
	$(KUBECTL) apply -f argocd/root.yaml
	@echo "watch: kubectl -n argocd get applications -w"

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
	@scripts/wait.sh

.PHONY: status
status: ## Argo CD Applications and Gravitee pods
	$(KUBECTL) -n argocd get applications
	$(KUBECTL) -n gravitee get pods

.PHONY: ping
ping: ## 3. north-south smoke test, direct and through the APIM gateway
	curl -fsS http://ping.localhost/ && echo
	curl -fsS http://gateway.localhost/ping && echo

.PHONY: urls
urls: ## where everything is, and the default logins
	@echo "  Argo CD        http://argocd.localhost/          admin / make argocd-password"
	@echo "  APIM console   http://apim.localhost/console/    admin / admin"
	@echo "  APIM portal    http://apim.localhost/portal-ui/"
	@echo "  APIM gateway   http://gateway.localhost/         try /ping"
	@echo "  AM console     http://am.localhost/              admin / adminadmin"
	@echo "  AM gateway     http://auth.localhost/"
	@echo "  ping           http://ping.localhost/"

.PHONY: argocd-password
argocd-password: ## print Argo CD's initial admin password
	@$(KUBECTL) -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo

.PHONY: validate
validate: ## render every layer and chart locally (needs kustomize and helm)
	@set -e; for d in platform gravitee/data gravitee/routes gravitee/gko argocd/apps argocd/install; do \
	  kustomize build --enable-helm $$d >/dev/null && echo "  ok  $$d"; done
	@set -e; for a in apim:4.14.2 am:4.14.0 ae:3.0.4; do n=$${a%%:*}; v=$${a#*:}; \
	  helm template $$n $$n --repo https://helm.gravitee.io --version $$v -n gravitee \
	    -f gravitee/values/$$n.yaml >/dev/null && echo "  ok  $$n $$v"; done

.PHONY: fork
fork: ## point Argo CD at your fork: make fork REPO=https://github.com/you/gravitee-kind.git
	@test -n "$(REPO)" || { echo "usage: make fork REPO=https://github.com/<you>/gravitee-kind.git"; exit 1; }
	@grep -rl '$(REPO_URL)' argocd | xargs sed -i.orig 's#$(REPO_URL)#$(REPO)#g'
	@sed -i.orig 's#^REPO_URL .*#REPO_URL     := $(REPO)#' Makefile
	@echo "repoURL is now $(REPO). Delete the *.orig backups, commit and push, then 'make bootstrap'."

.PHONY: down
down: ## delete the cluster
	kind delete cluster --name $(CLUSTER)
