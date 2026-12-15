# k8s-order-saga

[![ci](https://github.com/jmmorell/k8s-order-saga/actions/workflows/ci.yml/badge.svg)](https://github.com/jmmorell/k8s-order-saga/actions/workflows/ci.yml)

A Kubernetes portfolio project. Five Go services run an order saga by choreography over NATS JetStream: `orders` takes the order, `inventory` reserves stock, `payments` charges, and a failed payment releases the stock again (compensation). The saga runs on Kubernetes (kind locally, GKE once), deployed by Argo CD from Git, with OpenTelemetry observability, SLO alerts, Pod Security and default-deny NetworkPolicies, failure drills, and KEDA autoscaling on NATS consumer lag.

## Architecture

```mermaid
flowchart LR
    client(["Client"]) -->|"POST /orders"| gw["Envoy Gateway<br/>(Gateway API)"]
    gw --> orders

    subgraph shop["Saga services"]
        orders["orders"]
        inventory["inventory"]
        payments["payments<br/>1-3 replicas (KEDA)"]
        notifications["notifications"]
        loadgen["loadgen"]
    end

    nats[("NATS JetStream")]
    pg[("Postgres<br/>one database per service")]
    mailpit["Mailpit"]

    orders & inventory & payments & notifications <-->|"events"| nats
    loadgen --> orders
    orders & inventory & payments --> pg
    notifications --> mailpit

    shop -->|"OTLP"| otel["OTel Collector"]
    otel --> tempo["Tempo"] & prom["Prometheus"] & loki["Loki"]
    tempo & prom & loki --> grafana["Grafana"]
    prom --> am["Alertmanager"] --> mailpit

    git[("GitHub repo")] -->|"pull"| argo["Argo CD"] -->|"sync"| shop
    keda["KEDA"] -->|"consumer lag"| payments
```

Twelve more diagrams (saga flow, event topology, NetworkPolicies, GitOps, GKE) are in [docs/architecture-diagrams.md](docs/architecture-diagrams.md).

## Screenshots

![A saga trace across the services in Grafana Tempo](docs/images/saga-trace.png)
*One order as a single trace across `orders`, `inventory`, `payments` and `notifications`.*

![The saga dashboard in Grafana](docs/images/saga-dashboard.png)
*The saga dashboard: order outcomes, latency and the SLO.*

## What it demonstrates

- **Day 1:** five Go services, idempotent event handlers, at-least-once delivery, Docker Compose. [Guide](docs/guide.md#run-it)
- **Day 2:** a kind cluster, one generic Helm chart for every service, Gateway API with Envoy Gateway. [Tour](docs/day2-tour.md)
- **Day 3:** OpenTelemetry traces, metrics and logs into Tempo, Prometheus and Loki; a dashboard, an SLO and alerts. [Tour](docs/day3-tour.md)
- **Day 4:** Pod Security Admission, default-deny NetworkPolicies, CI, and GitOps with Argo CD. [Tour](docs/day4-tour.md)
- **Day 5:** one run on GKE with Cloud SQL through the Auth Proxy and Workload Identity, all created by Terraform and destroyed after. [Tour](docs/day5-tour.md), [evidence](docs/evidence/gcp/)
- **Day 6:** failure drills through Git (a payment outage, a bad rollout), a real incident (JetStream full) and its fix, and KEDA scaling on NATS lag. [Tour](docs/day6-tour.md), [evidence](docs/evidence/drills/)

## Decisions

| ADR | Decision |
|---|---|
| [0001](docs/adr/0001-monorepo-single-module.md) | Monorepo with a single Go module |
| [0002](docs/adr/0002-nats-jetstream-choreography.md) | NATS JetStream and choreography for the order saga |
| [0003](docs/adr/0003-at-least-once-idempotency-no-outbox.md) | At-least-once delivery, idempotent handlers, no outbox |
| [0004](docs/adr/0004-database-per-service.md) | One logical database per service |
| [0005](docs/adr/0005-kind-local-cluster.md) | kind as the local Kubernetes cluster |
| [0006](docs/adr/0006-generic-helm-chart.md) | One generic Helm chart for the Go services |
| [0007](docs/adr/0007-gateway-api-envoy-gateway.md) | Gateway API with Envoy Gateway as the entry point |
| [0008](docs/adr/0008-observability-stack.md) | Observability: OTel Collector, Tempo, Loki, Prometheus and Grafana |
| [0009](docs/adr/0009-network-policies-and-pod-security.md) | Pod Security Admission and default-deny NetworkPolicies |
| [0010](docs/adr/0010-gitops-pull-model.md) | GitOps with Argo CD (pull model) |
| [0011](docs/adr/0011-gcp-gke-cloud-sql.md) | One-off run on GKE with Cloud SQL, created by Terraform |
| [0012](docs/adr/0012-keda-autoscaling-on-nats-lag.md) | KEDA scales payments on its NATS consumer lag |

## Built with AI agents

The code in this repository was written by AI agents under the author's direction. The author chose the scope and the architecture, approved every design, plan and ADR before it was built, and reviewed the work. The author also ran every guided tour, the GKE run and the failure drills, and handled the JetStream incident that came up during them.

## Cost

The day-5 GKE run, from the December 2026 billing report:

| Service | Usage (EUR) |
|---|---|
| Compute Engine | 0.26 |
| Kubernetes Engine | 0.21 |
| Networking | 0.07 |
| Cloud SQL | 0.02 |
| **Total usage** | **0.56** |
| **Paid** (all covered by credits) | **0.00** |

Everything else runs locally on kind and costs nothing.

## Roadmap (iteration 2)

- A transactional outbox in `orders`, so an order is never left `PENDING` without its event ([ADR 0003](docs/adr/0003-at-least-once-idempotency-no-outbox.md)).
- A version marker on the JetStream streams, so an older pod cannot reset newer stream limits.
- A JetStream-level readiness check for `nats` instead of a connection-level one.
- shellcheck on `scripts/` in CI.
- The third drill (losing a worker node) and written postmortems for the drills.

More in [docs/backlog.md](docs/backlog.md).

## Run it

```sh
make up && make smoke   # Docker Compose: the whole saga, then a confirmed and a cancelled order
make local-up           # kind: the cluster, the platform and Argo CD, which deploys the services
```

Everything else (GKE, the drills, every make target) is in the [guide](docs/guide.md); the author's day-by-day self-checks are in [docs/checkpoints.md](docs/checkpoints.md).
