# Day 5 — GKE + Cloud SQL with Terraform: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The day-4 stack runs once on GCP and is then destroyed.
- `make gcp-up` creates the GCP infrastructure with Terraform: VPC, a zonal GKE Standard cluster on spot nodes, and Cloud SQL for PostgreSQL. It then installs the same platform, observability stack and Argo CD that kind gets.
- Argo CD deploys the workload from Git, as it does on kind. The services reach Cloud SQL through a Cloud SQL Auth Proxy sidecar that authenticates with Workload Identity.
- `orders` is reachable over HTTP on a public IP through the GKE Gateway.
- `make gcp-evidence` captures the evidence, and `make gcp-down` destroys everything and proves that nothing billable is left.

**Architecture:** Three layers, each owned by one tool.
- **Infrastructure** (`infra/gcp/`, Terraform): one root module with its remote state in GCS. It creates the network, GKE, Cloud SQL, the database user and password, and the IAM bindings Workload Identity needs.
- **Bootstrap** (`scripts/gcp-up.sh`): sets up the same pieces `local-up.sh` installs, minus Postgres and Envoy Gateway. Shared functions move to `scripts/lib/cluster.sh`, so both scripts run the same code with a different kube context and values overlay.
- **Workload** (Argo CD): the same app-of-apps and the same `deploy/local/values/<service>.yaml`, so CI's tag bump reaches both clusters. On GCP, an overlay `deploy/gcp/values/<service>.yaml` is layered on top, and the NetworkPolicies come from a kustomization that patches `deploy/local/policies`.

GCP-specific values that must stay out of Git (the project ID and the Cloud SQL instance connection name) reach Argo CD as helm parameters of the root Application, in the same way as the revision does today.

**Tech Stack:** Terraform (`hashicorp/google`, `hashicorp/random`) with a GCS backend; GKE Standard (Dataplane V2, Workload Identity Federation for GKE, GKE Gateway API); Cloud SQL for PostgreSQL 17; Cloud SQL Auth Proxy v2 as a native sidecar; kustomize (built into kubectl and Argo CD); gcloud.

**Spec:** `docs/superpowers/specs/2026-11-12-k8s-portfolio-design.md` (§6 "GCP" and "Security", §7 day 5, §11 roadmap)

## Global Constraints

- Everything in the repo is in **English**.
- **Location:** region `europe-west1`, zone `europe-west1-b` (Terraform variable defaults). The project ID has **no default** and is never committed. It comes from `GCP_PROJECT`, and the state bucket from `TF_STATE_BUCKET`.
- **Cluster:**
  - GKE Standard, **zonal**, named `order-saga`.
  - **Dataplane V2** (`ADVANCED_DATAPATH`), **Workload Identity** (`<project>.svc.id.goog`), Gateway API channel `CHANNEL_STANDARD`, release channel `REGULAR`.
  - Logging and monitoring limited to `SYSTEM_COMPONENTS`, because workload telemetry goes to our own stack (ADR 0008).
  - `deletion_protection = false`.
  - The default node pool is removed. A node pool `pool` has **3 × `e2-standard-2`, spot**, a 30 GB `pd-balanced` disk and `GKE_METADATA`.
- **Cloud SQL:**
  - `POSTGRES_17`, edition `ENTERPRISE`, tier `db-f1-micro`, zonal, 10 GB disk.
  - No backups, `deletion_protection = false`.
  - Public IP with **no authorized networks**: only the Auth Proxy, through IAM, can connect.
  - Databases `orders`, `inventory`, `payments`.
  - User `saga`, with a password from `random_password` (32 characters, no special characters).
- **Workload Identity:**
  - No Google service accounts. Terraform grants `roles/cloudsql.client` directly to the Kubernetes principals `ns/shop/sa/{orders,inventory,payments}`:
    `principal://iam.googleapis.com/projects/<number>/locations/global/workloadIdentityPools/<project>.svc.id.goog/subject/ns/shop/sa/<svc>`
  - ServiceAccount tokens stay unmounted (day 4). Task 4 verifies that the proxy still gets credentials.
- **The proxy:**
  - Runs as a **native sidecar**: an `initContainers` entry with `restartPolicy: Always`.
  - Its image is `gcr.io/cloud-sql-connectors/cloud-sql-proxy` with an explicit tag, pinned in `deploy/local/versions.env` and written into the chart's defaults.
  - It listens on `127.0.0.1:5432` and meets the same `restricted` securityContext as the services.
  - Each service's `DATABASE_URL` on GCP is `postgres://saga:$(POSTGRES_PASSWORD)@127.0.0.1:5432/<db>?sslmode=disable&pool_max_conns=4`. The proxy already encrypts the link, and `db-f1-micro` allows only 25 connections.
- **Secrets:**
  - Terraform generates the database password. `gcp-up.sh` copies it from `terraform output -raw db_password` into Secret `postgres` (key `password`) in `shop`, only if that Secret is absent.
  - `grafana-admin` is created exactly as on kind.
  - Nothing prints a password, and `terraform.tfvars`, `*.tfstate`, `.terraform/` and backend config files are git-ignored.
- **Entry:**
  - A GKE Gateway of class `gke-l7-global-external-managed`, named `shop`, listening on HTTP port 80.
  - It reuses `deploy/local/gateway/httproute.yaml` unchanged.
  - A `HealthCheckPolicy` points the load balancer's health check at `/healthz` on port 8080.
- **Pod Security** levels are the same as on kind (v1.37 labels, `deploy/local/platform/namespaces.yaml`). `envoy-gateway-system` is not created on GKE.
- **NetworkPolicies:** `deploy/gcp/policies/kustomization.yaml` reuses every file in `deploy/local/policies`, with these patches:
  - `orders-ingress` also admits the Google load balancer and health-check ranges `35.191.0.0/16` and `130.211.0.0/22` on TCP 8080.
  - `egress-postgres` is replaced by `egress-cloudsql`:
    - TCP 3307 to the instance's IP (`0.0.0.0/0` minus RFC 1918 is acceptable, because the instance IP is only known after apply);
    - TCP 443 for the Cloud SQL Admin API;
    - the GKE metadata server: `169.254.169.252/32` port 988 and `169.254.169.254/32` port 80.

    All of it applies to `orders`, `inventory` and `payments` only.
- **Kube contexts:** every `kubectl` and `helm` call passes an explicit context, as on kind. On GCP it is `gke_${GCP_PROJECT}_europe-west1-b_order-saga`.
- **Pinned versions:** the Terraform CLI image, the providers (exact versions, with `.terraform.lock.hcl` committed for `linux_amd64`, `darwin_arm64` and `darwin_amd64`) and the proxy image are pinned. Third-party images are pinned by digest in `deploy/local/versions.env`, as on day 4.
- **Offline checks only:** no task may call a GCP API. Terraform is checked with `terraform init -backend=false`, `fmt -check` and `validate` inside the pinned container, and manifests with `helm template`, `kubectl kustomize` and kubeconform. The real `apply` is the author's step (Task 6), because it spends money.
- **Unchanged behaviour on kind:** after every task:
  - `make local-up` stays idempotent;
  - `make local-smoke` prints `SMOKE OK`, `make obs-check` `OBS OK`, `make policy-test` `POLICY OK`, `make chart-test` `CHART OK`;
  - `make lint` reports 0 issues and `go test -race ./...` passes;
  - the CI tag bump still edits only `deploy/local/values/*.yaml`.
- **The evidence must never show the project ID, a password or a token.** `docs/evidence/gcp/` holds only redacted text and the author's screenshots.

## Review Focus

1. **`make gcp-down` leaves billable resources behind.** The GKE Gateway controller creates forwarding rules, backend services and NEGs that Terraform does not know about, and they block deleting the VPC. `gcp-down` deletes the Gateway first, waits until its load-balancer resources are gone, runs `terraform destroy`, and then lists any leftover compute and SQL resources, failing if there are any. Task 4 tests the ordering with a dry-run mode that prints the commands.
2. **The proxy has no credentials** with `automountServiceAccountToken: false`, or the NetworkPolicies block the metadata server. The service then never becomes Ready. Task 6 checks that the proxy logs show "ready for new connections" and that `gcp-policy-test` passes; the tour says what to look at if not.
3. **The load balancer marks `orders` unhealthy.** GKE's default health check hits `/`, which returns 404, or the health-check ranges are blocked. The Gateway is Programmed but returns 502. Task 3 adds the `HealthCheckPolicy` and the ingress patch. `gcp-smoke` waits for a 2xx through the public IP before it posts orders.
4. **kube-prometheus-stack on GKE alerts on control-plane parts it cannot scrape** (scheduler, controller-manager, etcd, kube-proxy). An Alertmanager email then arrives that has nothing to do with the saga. Task 2's `deploy/gcp/values/kube-prometheus-stack.yaml` disables those scrapes and their rules.
5. **Running `make gcp-up` twice, or after a partial failure:**
   - Terraform converges.
   - The Secret is not regenerated with a different password (it comes from state, and is created only if absent).
   - Helm upgrades are idempotent.

   Task 4 makes every step idempotent, and the tour runs `gcp-up` twice.

---

## File Structure

```
infra/gcp/
  versions.tf       # terraform + provider pins, backend "gcs" {} (bucket via -backend-config)
  variables.tf      # project_id (required), region, zone
  main.tf           # APIs, VPC + subnet with secondary ranges, GKE cluster + node pool
  cloudsql.tf       # instance, 3 databases, user, random_password, IAM for the 3 KSAs
  outputs.tf        # cluster_name, zone, instance_connection_name, db_user, db_password (sensitive)
  .terraform.lock.hcl
deploy/gcp/
  root.yaml                       # root Application for GCP (placeholders filled by gcp-up.sh)
  gateway/gateway.yaml            # Gateway shop, class gke-l7-global-external-managed
  gateway/healthcheckpolicy.yaml
  policies/kustomization.yaml     # ../../local/policies/* + patches
  policies/patches/*.yaml
  values/{orders,inventory,payments}.yaml   # cloudSqlProxy + DATABASE_URL overlay
  values/kube-prometheus-stack.yaml         # GKE differences only
scripts/
  lib/cluster.sh    # shared bootstrap functions, extracted from local-up.sh
  gcp-up.sh  gcp-down.sh  gcp-smoke.sh  gcp-evidence.sh  tf-check.sh
docs/adr/0011-gcp-gke-cloud-sql.md
docs/day5-tour.md
docs/evidence/gcp/        # filled in during the live run
```

---

### Task 1: ADR 0011 and the Terraform module

**Files:**
- Create: `docs/adr/0011-gcp-gke-cloud-sql.md`, `infra/gcp/*`, `scripts/tf-check.sh`
- Modify: `deploy/local/versions.env` (`TERRAFORM_IMAGE`), `Makefile` (`tf-check`), `.github/workflows/ci.yml` (job `terraform`), `.gitignore`

**Interfaces:**
- Produces: Terraform outputs `cluster_name`, `zone`, `instance_connection_name`, `db_user`, `db_password` (sensitive). Variables `project_id`, `region="europe-west1"`, `zone="europe-west1-b"`. `make tf-check` prints `TF OK`.

- [ ] **Step 1: Write ADR 0011.** It records these decisions, each with the alternative it rejected:
  - Cloud SQL through the proxy sidecar, rather than private IP. Private IP is on the roadmap (§11).
  - Workload Identity principals with no Google service account.
  - A password user rather than IAM database authentication: principals cannot be IAM database users.
  - The GKE Gateway rather than Envoy Gateway, because GKE provides the load balancer.
  - Overlays rather than a second copy of the values.
  - Plan B: in-cluster Postgres, as the spec describes.
- [ ] **Step 2: Write `scripts/tf-check.sh`** and the `tf-check` target. It runs `$TERRAFORM_IMAGE` in Docker on `infra/gcp`: `init -backend=false -input=false`, then `fmt -check -recursive`, then `validate`. It prints `TF OK`.
- [ ] **Step 3: Run `make tf-check`.** Expected: it fails, because the module does not exist yet.
- [ ] **Step 4: Write `infra/gcp`** to the Global Constraints:
  - `google_project_service` for `container`, `sqladmin` and `compute`, with `disable_on_destroy = false`;
  - the subnet is `10.10.0.0/20`, with secondary ranges `pods` (`10.20.0.0/16`) and `services` (`10.30.0.0/20`);
  - every resource depends on the APIs it uses.
- [ ] **Step 5: Generate the lock file** with `providers lock` for the three platforms (in the container), then run `make tf-check`. Expected: `TF OK`.
- [ ] **Step 6: Add the CI job `terraform`,** which runs `scripts/tf-check.sh`, and check it with `make ci-local` or actionlint.
- [ ] **Step 7: Commit:** `feat(infra): terraform module for GKE and Cloud SQL (ADR 0011)`.

### Task 2: Chart and Argo CD support for the GCP overlay

**Files:**
- Modify: `charts/service/values.yaml`, `charts/service/templates/deployment.yaml`, `deploy/argocd/apps/values.yaml`, `deploy/argocd/apps/templates/applications.yaml`, `scripts/chart-test.sh`, `deploy/local/versions.env` (`CLOUD_SQL_PROXY_IMAGE`)
- Create: `deploy/gcp/root.yaml`, `deploy/gcp/values/{orders,inventory,payments,kube-prometheus-stack}.yaml`

**Interfaces:**
- Produces, chart values:
  - `cloudSqlProxy.enabled` (bool, default `false`);
  - `cloudSqlProxy.instance` (string; required when enabled);
  - `cloudSqlProxy.image`;
  - `cloudSqlProxy.resources`.
- Produces, apps chart values:
  - `valuesOverlay` (`""` or a repo path such as `deploy/gcp/values`);
  - `policiesPath` (default `deploy/local/policies`);
  - `cloudSqlInstance` (`""`).

  When `valuesOverlay` is set, each service Application adds `../../<valuesOverlay>/<svc>.yaml` with `ignoreMissingValueFiles: true`. When `cloudSqlInstance` is set, it passes the helm parameter `cloudSqlProxy.instance`.
- Produces: `deploy/gcp/root.yaml` holds the literal placeholders `REVISION` and `CLOUDSQL_INSTANCE`, which Task 4 replaces with `sed`.

- [ ] **Step 1: Extend `scripts/chart-test.sh`** with failing cases:
  - `orders` rendered with `deploy/gcp/values/orders.yaml` and `cloudSqlProxy.instance=p:r:i` has an initContainer `cloud-sql-proxy` with `restartPolicy: Always`, the arguments `--port=5432`, `--address=127.0.0.1` and `p:r:i`, and the restricted securityContext.
  - Without the overlay, it has no initContainers (local unchanged).
  - Enabled without an instance, it fails to render with a clear message.
  - The apps chart, rendered with the GCP values, lists the overlay valueFile, the parameter, and `policies` with path `deploy/gcp/policies`. With the defaults, its output is byte-identical to the output before this task (save it first).
  - kubeconform passes on every render.
- [ ] **Step 2: Run `make chart-test`.** Expected: FAIL on the new cases.
- [ ] **Step 3: Implement the chart and apps changes, and the overlay files.** The overlays for the three database services set `cloudSqlProxy.enabled: true` and the GCP `DATABASE_URL`. `kube-prometheus-stack.yaml` disables `kubeControllerManager`, `kubeScheduler`, `kubeEtcd` and `kubeProxy`, and the default rules that target them.
- [ ] **Step 4: Run `make chart-test`.** Expected: `CHART OK`.
- [ ] **Step 5: Run the kind regression.** With `ARGOCD_REVISION=day5/gke-terraform make local-up` after pushing the branch, `make local-smoke` → `SMOKE OK`. Argo CD shows no diff on the local services.
- [ ] **Step 6: Commit:** `feat(deploy): Cloud SQL proxy sidecar and GCP overlay in the app-of-apps`.

### Task 3: GKE Gateway and NetworkPolicies

**Files:**
- Create: `deploy/gcp/gateway/gateway.yaml`, `deploy/gcp/gateway/healthcheckpolicy.yaml`, `deploy/gcp/policies/kustomization.yaml`, `deploy/gcp/policies/patches/*.yaml`
- Modify: `scripts/chart-test.sh` (render and validate `deploy/gcp`), `scripts/policy-test.sh`

**Interfaces:**
- Produces:
  - `kubectl kustomize deploy/gcp/policies` renders every local policy, plus the two GCP changes. It contains no `egress-postgres`.
  - `scripts/policy-test.sh` reads `KUBE_CONTEXT` (default `kind-order-saga`) and `TARGET` (`kind` or `gcp`, default `kind`). With `TARGET=gcp`, it skips `envoy-gateway-system` and the Postgres probes and adds a probe: `shop` pods other than the three database services cannot reach `169.254.169.252:988`.

- [ ] **Step 1: Write the failing checks in `chart-test.sh`.** The kustomize output contains `orders-ingress` with both ipBlocks and `egress-cloudsql` with the four destinations. It must still contain every other policy name from `deploy/local/policies` (compare the lists). kubeconform passes on the policies and the gateway files, skipping the CRD kind `HealthCheckPolicy`.
- [ ] **Step 2: Run `make chart-test`.** Expected: FAIL.
- [ ] **Step 3: Write the gateway, the kustomization and its patches, and the `policy-test.sh` parameters.** Kind behaviour must stay identical.
- [ ] **Step 4: Run `make chart-test`.** Expected: `CHART OK`. `make policy-test` on kind → `POLICY OK`.
- [ ] **Step 5: Commit:** `feat(deploy): GKE Gateway and NetworkPolicies for GCP`.

### Task 4: Bootstrap scripts and Makefile

**Files:**
- Create: `scripts/lib/cluster.sh`, `scripts/gcp-up.sh`, `scripts/gcp-down.sh`, `scripts/gcp-smoke.sh`, `scripts/gcp-evidence.sh`
- Modify: `scripts/local-up.sh`, `Makefile`

**Interfaces:**
- Consumes: Task 1's outputs; Task 2's `deploy/gcp/root.yaml` placeholders and overlay paths; Task 3's gateway and policies.
- Produces:
  - `scripts/lib/cluster.sh` defines `ensure_grafana_secret`, `install_nats`, `install_mailpit`, `install_observability`, `install_argocd` and `wait_apps`. They read `CTX` and `VALUES_OVERLAY`: when `deploy/<overlay>/values/<chart>.yaml` exists, it is added as a second `-f`.
  - Make targets:
    - `gcp-up`, `gcp-smoke`, `gcp-policy-test`, `gcp-evidence`, `gcp-down`, all needing `GCP_PROJECT` (and `TF_STATE_BUCKET` for up/down);
    - `GCP_DRY_RUN=1` prints the commands without running them;
    - `gcp-smoke` prints `SMOKE OK`, and `gcp-down` prints `GCP CLEAN`.

- [ ] **Step 1: Extract `scripts/lib/cluster.sh`** from `local-up.sh`, moving functions without changing them. Then run `make local-down && make local-up && make local-smoke && make obs-check && make policy-test`. Expected: `SMOKE OK`, `OBS OK`, `POLICY OK`, with `local-up` run twice.
- [ ] **Step 2: Write `gcp-up.sh`.** It does the following, in order:
  1. Checks the prerequisites: `gcloud`, `terraform`, `kubectl`, `helm`, application-default credentials, and both environment variables, failing with the missing item.
  2. Runs `terraform init` with `-backend-config=bucket=$TF_STATE_BUCKET`, then `apply` with `-var project_id`.
  3. Runs `gcloud container clusters get-credentials`.
  4. Applies the namespaces, minus `envoy-gateway-system`.
  5. Creates the Secrets: `postgres` in `shop` from the Terraform output, only if absent, and `grafana-admin`.
  6. Installs NATS, Mailpit and the observability stack (`VALUES_OVERLAY=gcp`; no metrics-server, because GKE ships one).
  7. Applies the gateway.
  8. Installs Argo CD.
  9. Applies `deploy/gcp/root.yaml` with the placeholders filled from `ARGOCD_REVISION` and the Terraform output.
  10. Waits for the Applications and for the Gateway address.
  11. Prints `http://<ip>/orders`.
- [ ] **Step 3: Write the other scripts.**
  - `gcp-smoke.sh`: `smoke.sh` with `ORDERS_URL=http://<gateway ip>` and a Mailpit port-forward, mirroring `local-smoke.sh`. It first waits up to 10 minutes for a 2xx through the load balancer.
  - `gcp-evidence.sh`: writes `docs/evidence/gcp/*.txt` (nodes, pods by namespace, Applications, gateway, the proxy log excerpt, the smoke output, `terraform state list`). It replaces the project ID with `<project>` in every file.
  - `gcp-down.sh`: deletes the Gateway and waits until `gcloud compute forwarding-rules list` and `network-endpoint-groups list` show nothing for the cluster, then runs `terraform destroy`. Last, it fails unless the instances, Cloud SQL instances, forwarding rules, addresses and disks lists are empty for the project, and prints `GCP CLEAN`.
- [ ] **Step 4: Dry-run all four.** Run each with `GCP_DRY_RUN=1 GCP_PROJECT=demo TF_STATE_BUCKET=demo` and check the printed order: Gateway deletion before `terraform destroy`, and no password in the output. Then run `bash -n` on every script.
- [ ] **Step 5: Commit:** `feat(scripts): gcp-up, gcp-smoke, gcp-evidence and gcp-down`.

### Task 5: Tour, README checkpoint and diagrams

**Files:**
- Create: `docs/day5-tour.md`
- Modify: `README.md` (GCP section + "Day 5 checkpoint"), `docs/architecture-diagrams.md` (new diagram "12. GCP deployment"), `docs/diagrams/*` (via `make diagrams`), `docs/backlog.md`, `docs/technical_glossary.md`

- [ ] **Step 1: Write `docs/day5-tour.md`** in the style of day 4, top to bottom:
  1. Prerequisites the author does by hand:
     - installing `gcloud` and `terraform`;
     - creating the project and linking billing;
     - a **budget alert** at 20 EUR with 50/90/100 % thresholds;
     - the GCS state bucket with versioning;
     - `gcloud auth login` and `gcloud auth application-default login`.
  2. The expected cost per hour, as a table:
     - 3 spot `e2-standard-2`;
     - `db-f1-micro`;
     - the forwarding rule;
     - the zonal cluster fee, covered by the free tier.
  3. `make gcp-up`, with what each phase does.
  4. Reading the Terraform plan.
  5. Workload Identity and the proxy logs.
  6. `make gcp-smoke`, `make gcp-policy-test`, then one trace and the dashboard in Grafana (screenshots into `docs/evidence/gcp/`).
  7. `make gcp-evidence`.
  8. `make gcp-down` and `GCP CLEAN`.
  9. Plan B, step by step.
  10. Troubleshooting for the five Review Focus items.
- [ ] **Step 2: Add the README GCP section and the Day 5 checkpoint**, and diagram 12: Terraform → GCP resources; the GKE cluster with namespaces; the proxy → Cloud SQL; the load balancer → Gateway → orders. Run `make diagrams && make diagrams-check`. Expected: `DIAGRAMS OK (12 diagrams)`.
- [ ] **Step 3: Commit:** `docs: day-5 tour, README, checkpoint and GCP diagram`.

### Task 6: Live run (the author, guided; the controller stops before it)

Not an agent task: it spends money and needs the author's GCP credentials. The controller stops after Task 5 and the final review. The author follows `docs/day5-tour.md`:
- `make gcp-up`, run twice;
- `make gcp-smoke` → `SMOKE OK`;
- `make gcp-policy-test` → `POLICY OK`;
- screenshots of a trace and the dashboard;
- `make gcp-evidence`;
- `make gcp-down` → `GCP CLEAN`.

Fixes found during the run go to this branch as their own commits. The author commits the evidence, and only then is the PR opened.
