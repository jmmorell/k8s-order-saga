# ADR 0012: KEDA scales payments on its NATS consumer lag

## Status

Accepted

## Context

Every service runs a fixed number of replicas from its values file (`orders` 2, the others 1). When a step of the saga falls behind, its JetStream consumer builds a backlog and the orders wait in `PENDING` until someone raises `replicaCount` in Git. `payments` is the step that falls behind first: each charge waits `PAYMENT_LATENCY_MS` (200 ms by default) for a simulated gateway, and a pod handles one message at a time (the JetStream `Consume` callback is serial), so one pod tops out at about five charges a second and much less when the gateway is slow. The day-6 drills want the system to absorb that without a human.

## Decision

### KEDA with the `nats-jetstream` trigger, not CPU

KEDA (chart `kedacore/keda`, `KEDA_CHART_VERSION` in `deploy/local/versions.env`) runs in namespace `keda`. The service chart renders a `ScaledObject` when `keda.enabled` is set; for `payments` it is:

- `minReplicaCount: 1`, `maxReplicaCount: 3`, `pollingInterval: 10`, `cooldownPeriod: 60`;
- trigger `nats-jetstream` on stream `INVENTORY`, consumer `payments`, account `$G` (NATS runs without accounts, so everything is in the global account), `lagThreshold: "10"`, read from `nats.platform.svc.cluster.local:8222`.

KEDA turns this into an HPA on an external metric: the target is 10 pending messages per replica. The operator reads `/jsz` from the NATS monitor port, so the NATS Service now exposes 8222 as well as 4222, and `nats-ingress` admits the KEDA operator on 8222 only.

A payment is I/O-bound: while it waits on the gateway the pod burns almost no CPU, so a CPU target would never fire while the backlog grows. The consumer lag is the thing the user feels (orders waiting), and it is what the drills look at.

### Only `payments`

`payments` is the only step with an artificial, tunable delay and the only one that falls behind under the load generator. `inventory` and `notifications` drain their consumers faster than `loadgen` fills them; `orders` serves HTTP and already runs two replicas. Scaling only where lag appears keeps the drill readable: one ScaledObject, one cause. The chart supports `keda` for any service; turning it on elsewhere is a values change.

### Replicas and Argo CD

When the chart renders a ScaledObject it leaves `spec.replicas` out of the Deployment, and `deploy/local/values/payments.yaml` has no `replicaCount`. Argo CD compares only the fields Git sets, so KEDA's count is not a drift and self-heal leaves it alone. Had the Deployment kept `replicas: 1`, Argo CD would reset every scale-up within seconds and the two controllers would fight. When the field disappears from Git, the first sync drops the replica count to the default of 1 once; from then on the HPA owns it.

### KEDA is bootstrap, installed by the scripts

`install_keda` runs in `local-up.sh` and `gcp-up.sh` after the platform and before Argo CD: the ScaledObject CRD must exist before Argo CD syncs `svc-payments`, or that sync fails. This is the same rule as for the Prometheus Operator and Gateway API CRDs. The namespace enforces Pod Security `restricted`: the chart's containers already run non-root with a read-only root filesystem, no capabilities and `RuntimeDefault` seccomp, and `deploy/local/values/keda.yaml` states it explicitly and sizes the pods for kind.

`keda` gets the same NetworkPolicy shape as `argocd`: default-deny ingress, allow from the same namespace (the metrics API server calls the operator on 9666), plus two narrow rules for the API server, which runs on the host network and cannot be selected by namespace or pod: `metrics-apiserver-ingress` (pod port 6443, the external metrics API) and `admission-webhooks-ingress` (pod port 9443). `make policy-test` probes the NATS flows from pods and the two API-server flows through the API server itself.

## Alternatives considered

- **HPA on CPU.** No new component, but the wrong signal for an I/O-bound consumer, as above: the backlog grows while the CPU stays flat.
- **KEDA's Prometheus scaler** on `nats_consumer_num_pending` from the NATS exporter. It works, but it puts Prometheus in the scaling path: its scrape interval adds delay, and a Prometheus outage (or the observability stack not being installed yet) stops scaling. The `nats-jetstream` scaler asks NATS directly, and needs only one more port in one NetworkPolicy.
- **A custom metrics adapter** (prometheus-adapter) and a plain HPA. More configuration than KEDA for the same result, and no scale-to-zero option later.

## Consequences

- One more namespace and three more Deployments in the bootstrap. KEDA's CRDs and webhooks are cluster-wide; they are owned by `local-up.sh` and `gcp-up.sh`, not by Argo CD.
- The replica count of `payments` is no longer in Git. Git sets the bounds (1 to 3); `kubectl -n shop get hpa keda-hpa-payments` shows the current count and why.
- `cooldownPeriod` only applies to scaling to zero; with `minReplicaCount: 1` the scale-down pace is the HPA's default stabilization window (300 s). Scale-up is fast, scale-down deliberately slow.
- Three replicas share one durable pull consumer, so messages are spread across them and still processed at least once (ADR 0003); per-order ordering was never guaranteed across redeliveries and is not needed by the saga.
- On GKE, `gcp-up` installs KEDA and the ScaledObject with the rest, but the autoscaling is not exercised live there: the one-off GKE run (ADR 0011) is not repeated for day 6. The kind measurements are in the day-6 tour.
