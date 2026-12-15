# Guide

The full reference behind the [README](../README.md): how to run the saga on Docker Compose, kind and GKE, and how each platform piece works.

## The saga

A customer posts an order to `orders`. There is no orchestrator: each service reacts to the events of the others. `inventory` reserves stock, `payments` simulates a charge, and `orders` closes the order as `CONFIRMED` or `CANCELLED`. When a payment fails, `inventory` releases the stock it reserved (compensation). `notifications` emails the final result to Mailpit, and `loadgen` produces a steady stream of random orders.

The application is the workload for a Kubernetes portfolio: later days add kind, Envoy Gateway, observability, GitOps and a GKE deployment. Each service has its own database (one Postgres server, three logical databases) and ships as a small distroless image.

```
POST /orders ─► orders: save PENDING ─► orders.created
orders.created      ─► inventory ─► inventory.reserved | inventory.rejected
inventory.reserved  ─► payments  ─► payments.succeeded | payments.failed
payments.failed     ─► inventory: release ─► inventory.released
inventory.rejected  ─► orders: CANCELLED(out_of_stock | unknown_sku) ─► orders.cancelled
payments.failed     ─► orders: CANCELLED(payment_failed)             ─► orders.cancelled
payments.succeeded  ─► orders: CONFIRMED                             ─► orders.confirmed
orders.confirmed / orders.cancelled ─► notifications
```

## Run it

Requires Docker with Compose.

```sh
make up      # creates .env with a random database password, builds the images, starts the stack
make smoke   # posts a confirmed and a cancelled order and checks the emails; prints SMOKE OK
make order   # posts one SKU-001 order and prints it (ORDERS_URL overrides the target)
make dlq     # message count of every JetStream stream (the dlq stream shows dead letters)
make logs    # follow the logs of all services
make down    # stop the stack and delete its volumes
```

| What | Where |
|---|---|
| Orders API | `http://localhost:8080` (`POST /orders`, `GET /orders/{id}`) |
| Mailpit (emails) | `http://localhost:8025` |
| NATS monitoring | `http://localhost:8222` |

```sh
curl -X POST localhost:8080/orders -H 'Content-Type: application/json' \
  -d '{"customer_email":"me@example.local","items":[{"sku":"SKU-001","qty":2}]}'
```

Products are `SKU-001` to `SKU-009` (stock 1000, restocked every minute) and `SKU-010`, which is always out of stock.

Each service can be built on its own, which is what the Kubernetes days will use:

```sh
docker build --build-arg SERVICE=orders -t k8s-order-saga/orders:dev .
```

### Inject failures

```sh
# every payment is declined: orders end CANCELLED (payment_failed) and stock is released
PAYMENT_FAILURE_RATE=1 docker compose up -d payments
# back to the default (10 %)
docker compose up -d payments
```

`PAYMENT_LATENCY_MS`, `RATE_PER_SEC` and `OUT_OF_STOCK_RATIO` work the same way. `docker compose stop nats` makes `POST /orders` return 503 until NATS is back.

### Tests

```sh
make test    # unit, integration and end-to-end tests; the last two start containers
make lint
```

`tests/e2e` runs the four services against real Postgres, NATS and Mailpit containers and covers the happy path, out of stock, unknown SKU and payment failure with compensation.

## Run on Kubernetes (kind)

Day 2 runs the same services on a three-node [kind](https://kind.sigs.k8s.io/) cluster, deployed with one generic Helm chart and reached through Envoy Gateway. Requires Docker, `kind`, `kubectl`, `helm` and `openssl`.

```sh
make local-up      # creates the cluster order-saga and installs everything; safe to re-run
make local-smoke   # same checks as make smoke, against the cluster; prints SMOKE OK
make local-status  # nodes and all pods
make local-reload  # rebuilds the images tagged dev, loads them into kind and restarts their Deployments (fails if none is tagged dev)
make local-dlq     # message count of every JetStream stream
make local-down    # deletes the cluster, its data and its Secret
```

The orders API is at `http://localhost:8080/orders`. Only the `/orders` path is routed; `/healthz` and `/readyz` return 404 from outside. Every `kubectl` and `helm` call passes the context `kind-order-saga`, so the cluster never mixes with your other contexts. (`kind create cluster` does switch kubectl's current context to `kind-order-saga`; the scripts never rely on it.)

After changing code, use `make local-reload`: re-running `make local-up` rebuilds and loads the `:dev` images but does not restart running pods. Since day 4 the services are deployed by Argo CD from Git (see "Deploy from Git" below), so a change to their values files or to `charts/service` reaches the cluster only once it is pushed to the branch Argo CD tracks.

Once `main` carries a release tag (a 7-hex SHA, see the release section of the day-4 tour), `make local-reload` has nothing to build and exits with an error, and branches cut from `main` inherit those tags. To work on local code again, on a branch: `scripts/bump-image-tag.sh dev`, commit and push the branch, `ARGOCD_REVISION=<branch> make local-up` (Argo CD tracks the branch), then `make local-reload`. Never merge those `dev` tags into `main`.

`make smoke` and `make local-smoke` retry the confirmed order up to 5 times when the simulated payment is declined.

Docker Compose and the kind cluster both use host port 8080, so run only one of them at a time. `make local-up` stops with a clear message if the port is taken (run `make down` first).

To understand every object, work through the guided tour: [docs/day2-tour.md](day2-tour.md).

## Observability

Day 3 makes the saga observable on the kind cluster. Every service sends traces, metrics and logs over OTLP to one OpenTelemetry Collector, which forwards them to Tempo (traces), Prometheus (metrics) and Loki (logs); Grafana shows all three, and Alertmanager mails saga alerts to Mailpit. `make local-up` installs all of it; nothing is exposed outside the cluster, so the UIs are reached by port-forward. See [ADR 0008](adr/0008-observability-stack.md).

```sh
make grafana       # Grafana on http://localhost:3000 (user admin; prints the command that reads the password)
make prom          # Prometheus on http://localhost:9090
make alerts        # Alertmanager on http://localhost:9093
make obs-check     # runs every dashboard and rule query against Prometheus; prints OBS OK
make rules-test    # unit-tests the SLO and alert rules with promtool (Docker, no cluster)
scripts/trace-check.sh <order_id>   # finds the order's trace in Tempo and its log line in Loki; prints TRACE OK, LOGS OK
```

`make grafana`, `make prom` and `make alerts` run until Ctrl-C. `make obs-check` needs a few minutes of loadgen traffic after a fresh `make local-up`, because the panels use 5-minute rates.

| Signal | Where | Look for |
|---|---|---|
| Traces | Grafana, Explore, Tempo | `{ span.order.id = "<order id>" }` |
| Logs | Grafana, Explore, Loki | `{service_name="orders"} \| trace_id="<trace id>"`; spans and log lines link to each other |
| Metrics | Grafana, dashboard **Order saga** | orders/s, final-state latency, SLO and burn rate, payment failures, dead letters, consumer backlog, stuck PENDING |
| Alerts | Mailpit (`kubectl --context kind-order-saga port-forward -n platform svc/mailpit 8025:8025`) | emails to `oncall@example.local` |

The SLO is "99 % of orders reach a final state within 5 s", with multi-window burn-rate alerts. The other saga alerts are a high payment failure ratio, dead-lettered events and orders stuck in PENDING (the safety net for the missing outbox). Dashboard and rules live in `charts/saga-observability`.

To understand every piece, work through the guided tour: [docs/day3-tour.md](day3-tour.md).

## Security

Day 4 locks the cluster down with what Kubernetes ships. See [ADR 0009](adr/0009-network-policies-and-pod-security.md).

- **Pod Security.** `shop` and `platform` enforce the `restricted` level: every pod runs as a non-root user, with all capabilities dropped, no privilege escalation and the default seccomp profile; anything else is rejected at admission. The namespaces running third-party charts (`observability`, `envoy-gateway-system`, `argocd`) enforce `baseline` and warn at `restricted`.
- **No ServiceAccount tokens.** Each service has its own ServiceAccount with no permissions and no token mounted; none of them calls the Kubernetes API.
- **Default-deny NetworkPolicies.** `shop` and `platform` deny all traffic in and out, then allow only the saga's flows (Envoy and loadgen to `orders`, the services to Postgres, NATS, Mailpit and the Collector, DNS). `observability` and `argocd` deny incoming traffic from other namespaces. The policies live in `deploy/local/policies/`.
- **Secret scan.** `make secrets-scan` runs gitleaks over the whole Git history; CI runs it on every push.

```sh
make policy-test   # Pod Security levels, rejected privileged pods, and 7 curl probes of the traffic matrix; prints POLICY OK
make secrets-scan  # gitleaks over the full history; prints SECRETS OK
```

Measured on kind (kindnet): kubelet probes and `kubectl port-forward` are not filtered by the policies, and a new pod's first second is not either. On GKE the policies must be re-verified.

## Deploy from Git

Day 4 also moves the workload to GitOps. Argo CD runs in the cluster and deploys the five services, the saga dashboard and rules, and the NetworkPolicies from this repository (an app-of-apps in `deploy/argocd/`); a change made with `kubectl` is reverted within seconds, and an object removed from Git is deleted. `make local-up` still installs the platform (Postgres, NATS, Mailpit, observability, Envoy Gateway, Argo CD) and then hands over. CI never gets cluster credentials: the cluster pulls. See [ADR 0010](adr/0010-gitops-pull-model.md).

```sh
make argocd                                   # Argo CD UI on https://localhost:8443 (user admin; prints the command that reads the password)
ARGOCD_REVISION=<branch> make local-up        # make the cluster track a branch instead of main
gh workflow run release.yml --ref main        # release: build, scan, push to GHCR, commit the new image tag to main
```

| Workflow | When | What |
|---|---|---|
| `.github/workflows/ci.yml` | every push and pull request | lint, tests, chart and rule tests, secret scan, bump-script test, actionlint |
| `.github/workflows/release.yml` | pull request | build the five images (amd64 and arm64) and scan them with Trivy; fixable HIGH/CRITICAL fails |
| `.github/workflows/release.yml` | manual dispatch from `main` | the same, then push `ghcr.io/jmmorell/k8s-order-saga/<service>:<short-sha>` and commit that tag to `deploy/local/values/*.yaml` on `main`; Argo CD rolls it out within a few minutes |

`make local-up` uses `ARGOCD_REVISION=main` unless told otherwise, and every run re-applies it: on a cluster that tracks a branch, `make local-up` without the variable moves it back to `main`. Once `main` carries a release tag, the nodes pull the images from GHCR, so the five packages must be public (GitHub may create them private on the first push: Package settings, Change visibility). A bad release is undone with `git revert` of the tag commit.

To understand every piece, work through the guided tour: [docs/day4-tour.md](day4-tour.md).

## Run on GKE (Google Cloud)

Day 5 runs the same saga once on Google Cloud and then destroys it. Terraform (`infra/gcp/`) creates a VPC, a zonal GKE Standard cluster on three spot nodes and a Cloud SQL Postgres, with its state in a GCS bucket. `make gcp-up` installs the platform and Argo CD on it, and Argo CD deploys the same services from Git, with a small overlay (`deploy/gcp/`). The three database services reach Cloud SQL through a Cloud SQL Auth Proxy sidecar that authenticates with Workload Identity (no key files, no Google service accounts), and `orders` is reachable on a public IP through a GKE Gateway. `make gcp-down` destroys everything and fails unless the project is empty of billable resources. See [ADR 0011](adr/0011-gcp-gke-cloud-sql.md).

This spends money (roughly 0.10 to 0.20 EUR per hour; see the tour) and needs a dedicated GCP project, a state bucket and a budget alert, all set up by hand as the tour describes.

```sh
export GCP_PROJECT=<project-id> TF_STATE_BUCKET=<bucket>
ARGOCD_REVISION=<branch> make gcp-up   # terraform apply, platform, Argo CD; safe to re-run (leave the variable out for main)
make gcp-smoke        # waits for the load balancer, then the same checks as make smoke; prints SMOKE OK
make gcp-policy-test  # the traffic matrix on GKE (Dataplane V2); prints POLICY OK
make gcp-evidence     # writes docs/evidence/gcp/*.txt with the project ID redacted
make gcp-down         # deletes the Gateway, terraform destroy, checks for leftovers; prints GCP CLEAN
make tf-check         # offline: terraform init -backend=false, fmt -check, validate; prints TF OK
```

`GCP_DRY_RUN=1` prints the commands of a `gcp-*` target instead of running them. `make gcp-up` switches kubectl's current context to GKE (the scripts always pass `--context`); go back with `kubectl config use-context kind-order-saga`. The project ID and the Cloud SQL instance name are never committed: they come from the environment and reach Argo CD as helm parameters.

To understand every piece, and to run it yourself, work through the guided tour: [docs/day5-tour.md](day5-tour.md).

## Failure drills and autoscaling (day 6)

Day 6 breaks the saga on purpose and writes down what happened. Two drills ran on kind, each as a Git commit that Argo CD applies (Git is the only way to change the workload): a payment outage (`PAYMENT_FAILURE_RATE=1`, the alert and compensation) and a bad rollout (a new `orders` pod that never becomes Ready, caught by `progressDeadlineSeconds` and the `SagaRolloutStuck` alert). The tour also describes a third drill, the loss of a worker node, which was not run. A real incident came on top: the JetStream store filled up and every publish failed, fixed by capping each stream's size and alerting on JetStream storage. Each leaves timestamped evidence and the author's notes under `docs/evidence/drills/`. KEDA scales `payments` on the lag of its NATS consumer, shown under load. See [ADR 0012](adr/0012-keda-autoscaling-on-nats-lag.md).

The first line makes the cluster follow the drill branch, the second builds the checked-out code as `drill-<sha>` and kind-loads it (never pushed), and `make drill-evidence` snapshots apps, rollout, events, nodes, alerts, metrics, emails and git into `docs/evidence/drills/<name>/`.

```sh
git switch day6/drills && ARGOCD_REVISION=day6/drills make local-up
make drill-image SVC=orders
make drill-evidence DRILL=payment-outage PHASE=during
make drill-evidence DRILL=payment-outage PHASE=after
```

The drills use the branch `day6/drills` while it exists; after the merge, any drill branch works the same way with `ARGOCD_REVISION=<branch>`.

To run the drills, work through the guided tour: [docs/day6-tour.md](day6-tour.md).

### Evidence

| Folder | What happened |
|---|---|
| [`payment-outage`](evidence/drills/payment-outage/) | Drill: every payment fails; alert, email and compensation |
| [`bad-rollout`](evidence/drills/bad-rollout/) | Drill: an `orders` pod that never becomes Ready; the rollout stalls, old pods keep serving |
| [`keda`](evidence/drills/keda/) | `payments` scales on consumer lag under load, then back down |
| [`jetstream-full`](evidence/drills/jetstream-full/) | Incident: the JetStream store filled up and orders returned 503 |

No postmortems were written; [`docs/postmortems/TEMPLATE.md`](postmortems/TEMPLATE.md) is ready for them.

## Delivery semantics

Events are delivered at least once. `notifications` has no database, so a
redelivered `orders.confirmed` or `orders.cancelled` event can send a
duplicate email.

## Known limitations

- **No outbox.** If `orders` crashes between committing an order and publishing `orders.created`, the order stays `PENDING` with no event. See ADR 0003.
- **A publish that times out can still have been accepted.** If `orders` deletes the order after a timeout on `orders.created` but the broker had already stored the event, the order is missing for the client while the saga continues: the result lands in `dlq.orders.*` and the stock stays reserved until the next restock. The outbox (iteration 2) removes this. See ADR 0003.
- **Duplicate emails are possible**, as described above.
- **Stopping a consumer does not wait for an in-flight handler.** A message being handled during shutdown is redelivered later, which idempotent handlers tolerate.
