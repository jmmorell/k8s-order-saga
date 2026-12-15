.PHONY: test test-short lint build up down logs smoke order dlq chart-test local-up local-down local-status local-smoke local-dlq local-reload grafana prom alerts rules-test drill-image drill-evidence obs-check secrets-scan policy-test ci-local argocd diagrams diagrams-check tf-check gcp-up gcp-smoke gcp-policy-test gcp-evidence gcp-down

test:
	go test -race ./...

test-short:
	go test -short -race ./...

lint:
	golangci-lint run

build:
	go build ./...

# Creates .env with a random database password on first use.
up:
	@test -f .env || { sed "s/^POSTGRES_PASSWORD=.*/POSTGRES_PASSWORD=$$(openssl rand -hex 16)/" .env.example > .env; echo "created .env"; }
	docker compose up --build -d

down:
	docker compose down --volumes

logs:
	docker compose logs --follow --tail=100

smoke:
	./scripts/smoke.sh

# Places one order and prints it. ORDERS_URL overrides the target.
order:
	@url=$${ORDERS_URL:-http://localhost:8080}; \
	id=$$(curl -fsS -X POST "$$url/orders" -H 'Content-Type: application/json' \
	  -d '{"customer_email":"make@example.local","items":[{"sku":"SKU-001","qty":1}]}' | sed -nE 's/.*"id":"([^"]+)".*/\1/p'); \
	test -n "$$id" || { echo "POST $$url/orders returned no order id" >&2; exit 1; }; \
	sleep 1; curl -fsS "$$url/orders/$$id"; echo

# Prints the message count of every JetStream stream (Compose NATS monitor).
dlq:
	@curl -fsS 'http://localhost:8222/jsz?streams=true' | python3 -c 'import json,sys; d=json.load(sys.stdin); [print(s["name"], s["state"]["messages"]) for a in d.get("account_details", []) for s in a.get("stream_detail", [])]'

# Lints, renders and validates charts/service for every service, charts/saga-observability and the
# Argo CD app-of-apps; needs helm, kubeconform and ruby, no cluster.
chart-test:
	./scripts/chart-test.sh

# Creates the kind cluster order-saga with NATS, Postgres, Mailpit, observability, Envoy Gateway and
# Argo CD, which deploys the five services from Git. ARGOCD_REVISION=<branch> tracks a branch
# instead of main. Idempotent.
local-up:
	./scripts/local-up.sh

local-down:
	./scripts/local-down.sh

local-status:
	kubectl --context kind-order-saga get nodes,pods -A -o wide

# Runs the smoke test against the kind cluster (orders via the gateway, Mailpit via port-forward).
local-smoke:
	./scripts/local-smoke.sh

# Prints the message count of every JetStream stream in the kind cluster.
local-dlq:
	./scripts/local-dlq.sh

# Rebuilds the images tagged dev, loads them into kind and restarts their Deployments (Argo CD's
# self-heal leaves a restart alone).
local-reload:
	./scripts/local-up.sh reload

# Port-forwards Grafana to http://localhost:3000 (user admin). Ctrl-C stops it.
grafana:
	@echo "Grafana on http://localhost:3000, user admin. Password:"
	@echo "  kubectl --context kind-order-saga -n observability get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 --decode; echo"
	kubectl --context kind-order-saga -n observability port-forward svc/kps-grafana 3000:80

# Port-forwards the Argo CD UI to https://localhost:8443 (self-signed certificate, user admin).
# Ctrl-C stops it.
argocd:
	@echo "Argo CD on https://localhost:8443, user admin. Initial password:"
	@echo "  kubectl --context kind-order-saga -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 --decode; echo"
	kubectl --context kind-order-saga -n argocd port-forward svc/argocd-server 8443:443

# Port-forwards Prometheus to http://localhost:9090. Ctrl-C stops it.
prom:
	kubectl --context kind-order-saga -n observability port-forward svc/kps-prometheus 9090:9090

# Port-forwards Alertmanager to http://localhost:9093. Ctrl-C stops it.
alerts:
	kubectl --context kind-order-saga -n observability port-forward svc/kps-alertmanager 9093:9093

# Unit-tests the saga alert and recording rules with promtool from the pinned Prometheus image.
rules-test:
	@. ./deploy/local/versions.env && docker run --rm \
	  -v "$(CURDIR)/charts/saga-observability/rules:/rules:ro" -w /rules \
	  --entrypoint promtool "$$PROMETHEUS_IMAGE" test rules saga.rules.test.yaml

# Builds one service from the checked-out (clean) tree as drill-<short-sha>, loads it into kind and
# points deploy/local/values/<SVC>.yaml at it; commits nothing and never pushes the image.
drill-image:
	@test -n "$(SVC)" || { echo "usage: make drill-image SVC=<orders|inventory|payments|notifications|loadgen>" >&2; exit 1; }
	./scripts/drill-image.sh "$(SVC)"

# Snapshots the kind cluster into docs/evidence/drills/<DRILL>/<PHASE>-*.txt; PHASE is during or after.
drill-evidence:
	@test -n "$(DRILL)" && test -n "$(PHASE)" || { echo "usage: make drill-evidence DRILL=<name> PHASE=<during|after>" >&2; exit 1; }
	./scripts/drill-evidence.sh "$(DRILL)" "$(PHASE)"

# Runs every dashboard and rule query against the live Prometheus; prints OBS OK.
obs-check:
	./scripts/obs-check.sh

# Scans the full git history for secrets with the pinned gitleaks image; prints SECRETS OK.
secrets-scan:
	./scripts/secrets-scan.sh

# Checks Pod Security (levels, rejected privileged pods, no violating pods) and the NetworkPolicies (curl probes) against the live cluster; prints POLICY OK.
policy-test:
	./scripts/policy-test.sh

# Lints the GitHub workflows with the pinned actionlint image (with shellcheck), then tests
# scripts/bump-image-tag.sh; prints BUMP OK. Needs docker.
ci-local:
	@. ./deploy/local/versions.env && docker run --rm -v "$(CURDIR):/repo:ro" -w /repo "$$ACTIONLINT_IMAGE" -color
	./scripts/bump-image-tag_test.sh

# Extracts the Mermaid diagrams of docs/architecture-diagrams.md into docs/diagrams/*.mmd and
# rebuilds the viewer docs/diagrams/index.html (open it in a browser).
diagrams:
	./scripts/diagrams.py

# Fails if docs/diagrams/ is out of date with docs/architecture-diagrams.md; prints DIAGRAMS OK.
diagrams-check:
	./scripts/diagrams.py --check

# Checks infra/gcp offline with the pinned Terraform image (init -backend=false, fmt -check, validate);
# prints TF OK. Needs docker; calls no GCP API.
tf-check:
	./scripts/tf-check.sh

# GKE + Cloud SQL (ADR 0011). GCP_PROJECT is required (never committed); gcp-up and gcp-down also
# need TF_STATE_BUCKET, an existing GCS bucket for the Terraform state. GCP_DRY_RUN=1 prints the
# commands instead of running them. These spend money: run make gcp-down when done.
need-gcp-project = @test -n "$(GCP_PROJECT)" || { echo "GCP_PROJECT is not set" >&2; exit 1; }
need-tf-bucket = @test -n "$(TF_STATE_BUCKET)" || { echo "TF_STATE_BUCKET is not set" >&2; exit 1; }

# Creates the cluster and the instance with Terraform, installs the platform and Argo CD, and prints
# the orders URL. ARGOCD_REVISION=<branch> tracks a branch instead of main. Idempotent.
gcp-up:
	$(need-gcp-project)
	$(need-tf-bucket)
	./scripts/gcp-up.sh

# Runs the smoke test through the Gateway's public IP once it answers 2xx; prints SMOKE OK.
gcp-smoke:
	$(need-gcp-project)
	./scripts/gcp-smoke.sh

# Runs scripts/policy-test.sh against the GKE cluster; prints POLICY OK.
gcp-policy-test:
	$(need-gcp-project)
	KUBE_CONTEXT=gke_$(GCP_PROJECT)_europe-west1-b_order-saga TARGET=gcp ./scripts/policy-test.sh

# Writes docs/evidence/gcp/*.txt with the project ID redacted.
gcp-evidence:
	$(need-gcp-project)
	./scripts/gcp-evidence.sh

# Deletes the Gateway and the PVCs, runs terraform destroy and checks the project; prints GCP CLEAN.
gcp-down:
	$(need-gcp-project)
	$(need-tf-bucket)
	./scripts/gcp-down.sh
