SHELL := /bin/bash
VENV  ?= $(CURDIR)/.venv
PY    := $(VENV)/bin/python
KUBECONFORM := docker run --rm -v $(CURDIR):/w -w /w ghcr.io/yannh/kubeconform:v0.7.0 \
  -strict -summary -ignore-missing-schemas \
  -schema-location default \
  -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

.DEFAULT_GOAL := help
help:        ## list targets
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-16s %s\n", $$1, $$2}'

up:          ## create the kind cluster and install the whole platform (about 10 minutes)
	./scripts/up.sh
deploy:      ## rebuild the app image and upgrade the Helm release
	./scripts/deploy.sh
down:        ## delete the cluster (the project-local kubeconfig goes with it)
	-KUBECONFIG=$(CURDIR)/.lab/kubeconfig kind delete cluster --name linkflare
	rm -rf .lab

test:        ## unit tests for the app (no cluster needed)
	cd app && $(PY) -m pytest -q
lint:        ## helm lint (dev+prod values), kubeconform, yamllint, shellcheck
	helm lint charts/linkflare -f charts/linkflare/values-dev.yaml
	helm lint charts/linkflare -f charts/linkflare/values-prod.yaml
	helm template linkflare charts/linkflare -f charts/linkflare/values-dev.yaml > .render-dev.yaml
	helm template linkflare charts/linkflare -f charts/linkflare/values-prod.yaml > .render-prod.yaml
	kubectl kustomize platform/overlays/dev > .render-platform-dev.yaml
	kubectl kustomize platform/overlays/prod > .render-platform-prod.yaml
	$(KUBECONFORM) .render-dev.yaml .render-prod.yaml .render-platform-dev.yaml .render-platform-prod.yaml
	@rm -f .render-*.yaml
	$(VENV)/bin/yamllint -c .yamllint .
	shellcheck -x -S style scripts/*.sh

smoke:       ## verify TLS, routing, network policy, helm test, HPA
	./scripts/smoke.sh
load:        ## 60 s of steady traffic through the Gateway (RATE=60 DURATION=60s)
	./scripts/load.sh $(or $(RATE),60) $(or $(DURATION),60s)
rollout-test: ## replace every API pod under load; must show 0 failed requests
	./scripts/drills.sh rollout
measure:     ## measure per-pod CPU/memory at a fixed load (feeds docs/measurements.md)
hpa-test:    
	./scripts/measure.sh

drill-drain: ## drain a node (no DB primary on it) under load
	./scripts/drills.sh drain
drill-drain-primary: ## drain the node running the Postgres primary under load
	./scripts/drills.sh drain-primary
drill-oom:   ## ship a release whose memory limit is too small
	./scripts/drills.sh oom
drill-dns:   ## take CoreDNS down for 40 s under load
	./scripts/drills.sh dns
drill-readiness: ## ship a release with a broken readiness probe
	./scripts/drills.sh readiness
drills: drill-oom drill-readiness drill-dns drill-drain drill-drain-primary rollout-test ## all failure drills
.PHONY: hpa-test help up deploy down test lint smoke load rollout-test measure drill-drain drill-drain-primary drill-oom drill-dns drill-readiness drills
