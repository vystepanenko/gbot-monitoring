CLUSTER := gbot-monitoring
GRAFANA_PORT ?= 3000

# Every target works with its own kubeconfig, never with the default one
export KUBECONFIG := $(HOME)/.kube/$(CLUSTER)

SHELL := /bin/bash

.PHONY: up cluster secret flux wait need-cluster token status grafana down

up: cluster secret flux wait

cluster:
	@if kind get clusters 2>/dev/null | grep -qx $(CLUSTER); then \
		kind export kubeconfig --name $(CLUSTER); \
	else \
		kind create cluster --name $(CLUSTER) --config kind.yaml --wait 2m; \
	fi

# The Secret must exist before Flux installs the bot
secret:
	@kubectl apply -f apps/gbot/namespace.yaml
	@if kubectl -n gbot get secret gbot >/dev/null 2>&1; then \
		echo "secret/gbot already exists"; \
	else \
		read -rsp 'Telegram bot token: ' token && echo \
		&& [ -n "$$token" ] || { echo 'The token is empty'; exit 1; }; \
		printf %s "$$token" | kubectl -n gbot create secret generic gbot --from-file=token=/dev/stdin; \
	fi

# Two steps: gotk-sync.yaml uses the CRDs from gotk-components.yaml
flux:
	kubectl apply --server-side --force-conflicts -f clusters/dev/flux-system/gotk-components.yaml
	kubectl wait --for=condition=Established --timeout=1m \
		crd/gitrepositories.source.toolkit.fluxcd.io crd/kustomizations.kustomize.toolkit.fluxcd.io
	kubectl apply --server-side --force-conflicts -k clusters/dev/flux-system

wait:
	kubectl -n flux-system wait kustomization/flux-system --for=condition=Ready --timeout=5m
	@echo 'Waiting for the monitoring stack, the first time it takes several minutes'
	kubectl -n flux-system wait kustomization/controllers kustomization/monitoring --for=condition=Ready --timeout=20m \
		|| { $(MAKE) --no-print-directory status; echo "Not ready yet, run 'make up' again"; exit 1; }
	kubectl -n flux-system wait kustomization/gbot --for=condition=Ready --timeout=5m \
		|| { $(MAKE) --no-print-directory status; kubectl -n gbot logs deployment/gbot --tail=1; \
			echo "The bot is not ready. If the token is wrong, replace it with 'make token'"; exit 1; }

need-cluster:
	@test -f $(KUBECONFIG) || { echo "There is no cluster yet, run 'make up' first"; exit 1; }

token: need-cluster
	@kubectl -n gbot delete secret gbot --ignore-not-found
	@$(MAKE) --no-print-directory secret
	@kubectl -n gbot delete pod --all
	@$(MAKE) --no-print-directory wait

status: need-cluster
	@kubectl get nodes
	@echo; kubectl get kustomizations.kustomize.toolkit.fluxcd.io,helmreleases.helm.toolkit.fluxcd.io -A
	@echo; kubectl get pods -A --field-selector metadata.namespace!=kube-system

grafana: need-cluster
	@echo 'Grafana: http://localhost:$(GRAFANA_PORT)'
	@kubectl -n monitoring port-forward svc/grafana $(GRAFANA_PORT):80

down:
	kind delete cluster --name $(CLUSTER)
	rm -f $(KUBECONFIG)
