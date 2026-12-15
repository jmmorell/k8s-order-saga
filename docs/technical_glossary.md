# Technical glossary

Every element and concept in the local Kubernetes cluster (`kind-order-saga`) and in the one-off GKE run, what it means, and where to find it in this cluster or this repository. Terms are grouped by topic and sorted alphabetically within each group. *Italics* point to another entry.

For the hands-on view, see the guided tours: [day 2](day2-tour.md) (cluster, Helm, Gateway), [day 3](day3-tour.md) (observability), [day 4](day4-tour.md) (security, GitOps), [day 5](day5-tour.md) (GKE, Cloud SQL, Terraform) and [day 6](day6-tour.md) (failure drills, KEDA). The design decisions are in the [ADRs](adr/).

## Contents

1. [Cluster and nodes](#1-cluster-and-nodes)
2. [Namespaces in this cluster](#2-namespaces-in-this-cluster)
3. [Workloads](#3-workloads)
4. [Configuration and secrets](#4-configuration-and-secrets)
5. [Networking and the way in](#5-networking-and-the-way-in)
6. [Storage](#6-storage)
7. [Health, resources and scheduling](#7-health-resources-and-scheduling)
8. [Security](#8-security)
9. [Packaging and deployment](#9-packaging-and-deployment)
10. [Messaging and the saga](#10-messaging-and-the-saga)
11. [Observability](#11-observability)
12. [CI and supply chain](#12-ci-and-supply-chain)
13. [Tooling and commands](#13-tooling-and-commands)
14. [Google Cloud and Terraform](#14-google-cloud-and-terraform)
15. [Failure drills and autoscaling](#15-failure-drills-and-autoscaling)

---

## 1. Cluster and nodes

**API server (kube-apiserver).**
- **What it is:** the front door of the cluster. Every `kubectl` command, controller and kubelet talks to it, and it stores the desired state in *etcd*.
- **In this cluster:** runs on the control-plane node. Pods reach it as the Service `kubernetes` in `default`.

**Cluster.** A set of *nodes* run by one *control plane*. Here it is a single local cluster named `order-saga`, created by *kind*.

**Context (kubeconfig context).**
- **What it is:** a named entry in `~/.kube/config` that says which cluster and user `kubectl` talks to.
- **In this cluster:** the context is `kind-order-saga`. Every script and command passes `--context kind-order-saga` (`--kube-context` for Helm) so it never touches another cluster by accident, for example OrbStack's own.

**Control plane.**
- **What it is:** the components that decide what runs where: the *API server*, *etcd*, the scheduler and the controller manager.
- **In this cluster:** they run on the node `order-saga-control-plane`.

**Controller.**
- **What it is:** a loop that watches objects and acts until the real state matches the desired state.
- **In this cluster:** the built-in controllers (Deployment, ReplicaSet, StatefulSet…), the *Prometheus Operator*, *Envoy Gateway* and *Argo CD* are all controllers.

**CoreDNS.**
- **What it is:** the cluster's DNS server. It resolves names like `postgres.platform.svc.cluster.local` to Service IPs.
- **In this cluster:** Deployment `coredns` in `kube-system`. Every default-deny namespace needs an explicit allow on port 53 to reach it (see *NetworkPolicy*).

**CRD (CustomResourceDefinition).**
- **What it is:** an extension that teaches the API server a new object type.
- **In this cluster:**
  - Gateway API: `GatewayClass`, `Gateway`, `HTTPRoute`;
  - Envoy Gateway: `EnvoyProxy`;
  - Prometheus Operator: `Prometheus`, `Alertmanager`, `ServiceMonitor`, `PodMonitor`, `PrometheusRule`;
  - Argo CD: `Application`;
  - KEDA: `ScaledObject`.

  CRDs are why the platform charts must be installed before anything that uses them ([ADR 0010](adr/0010-gitops-pull-model.md)).

**DaemonSet.**
- **What it is:** a workload that runs one pod on every node.
- **In this cluster:** `kindnet` and `kube-proxy` in `kube-system`. node-exporter was one, but it is disabled ([ADR 0009](adr/0009-network-policies-and-pod-security.md)).

**etcd.** The key-value database where the control plane keeps every object. It runs on the control-plane node.

**kind (Kubernetes IN Docker).**
- **What it is:** a tool that runs each Kubernetes node as a Docker container.
- **In this cluster:** 1 control plane + 2 workers. Config in `deploy/local/kind-cluster.yaml`, node image pinned in `deploy/local/versions.env` ([ADR 0005](adr/0005-kind-local-cluster.md)).

**kindnet.**
- **What it is:** kind's default network plugin (*CNI*).
- **In this cluster:** it gives pods their IPs and enforces *NetworkPolicies*. It runs as the DaemonSet `kindnet`.

**CNI (Container Network Interface).** The plugin that wires pod networking. Here it is *kindnet*; on GKE it would be Dataplane V2.

**kube-proxy.**
- **What it is:** a per-node component that turns *Service* IPs into routing rules to the backing pods.
- **In this cluster:** DaemonSet in `kube-system`.

**kubelet.** The agent on each node. It starts containers, runs *probes* and reports pod status. Prometheus scrapes it for container metrics.

**metrics-server.**
- **What it is:** a small add-on that collects CPU and memory per pod and node.
- **In this cluster:** Deployment in `kube-system`. It makes `kubectl top` work. It is not Prometheus.

**Node.** A machine (here, a Docker container) that runs pods: `order-saga-control-plane`, `order-saga-worker`, `order-saga-worker2`.

**OrbStack.** The Docker runtime on the Mac that runs the kind node containers.

---

## 2. Namespaces in this cluster

**Namespace.**
- **What it is:** a named partition of the cluster. Names, *RBAC*, *NetworkPolicies* and *Pod Security* levels apply per namespace.
- **In this cluster:** defined in `deploy/local/platform/namespaces.yaml`.

| Namespace | What lives there | Pod Security | Network |
|---|---|---|---|
| `shop` | The five Go services, the *Gateway* and the *HTTPRoute* | `restricted` | default-deny in and out |
| `platform` | *NATS*, *Postgres*, *Mailpit* | `restricted` | default-deny in and out |
| `observability` | *OTel Collector*, *Prometheus*, *Alertmanager*, *Grafana*, *Tempo*, *Loki*, *kube-state-metrics*, *Prometheus Operator* | `baseline` | default-deny in |
| `argocd` | *Argo CD* | `baseline` | default-deny in |
| `keda` | *KEDA* operator, metrics API server and admission webhooks | `restricted` | default-deny in |
| `envoy-gateway-system` | *Envoy Gateway* controller and the *Envoy proxy* | `baseline` | open |
| `kube-system` | *CoreDNS*, *kindnet*, *kube-proxy*, *metrics-server*, control-plane pods | not set | open |
| `local-path-storage` | *local-path provisioner* | not set | open |
| `default`, `kube-public`, `kube-node-lease` | Created by Kubernetes; nothing of ours | not set | open |

---

## 3. Workloads

**Container.**
- **What it is:** a process started from an *image*, with its own filesystem view.
- **In this cluster:** each Go service pod has one container. Third-party pods often add *sidecars*, for example a config reloader or a metrics exporter.

**Deployment.**
- **What it is:** a workload for stateless pods. It keeps N replicas running and replaces them with a rolling update when the pod template changes.
- **In this cluster:** the five services; `mailpit`; `kps-grafana`, `kps-operator`, `kps-kube-state-metrics` and `otel-collector`; `envoy-gateway` and the Envoy proxy; the Argo CD server, repo-server, redis and applicationset-controller; the KEDA operator, metrics API server and admission webhooks.

**Image.**
- **What it is:** a packaged filesystem plus a start command.
- **In this cluster:** the services use `ghcr.io/jmmorell/k8s-order-saga/<service>:<tag>`, built from `Dockerfile` on a *distroless* base.

**Init container.** A container that runs to completion before the main containers start. Some third-party charts use them, for example Argo CD's `copyutil`.

**Pod.**
- **What it is:** the smallest unit Kubernetes runs: one or more containers sharing a network namespace and volumes.
- **In this cluster:** pods are created by Deployments and StatefulSets, never by hand, except the short-lived probe pods of `make policy-test`.

**ReplicaSet.**
- **What it is:** the object a *Deployment* creates for each version of its pod template. It keeps the replica count for that version.
- **In this cluster:** during a rollout, the old and new ReplicaSets coexist. That is what keeps the old payments pod serving in the bad-rollout drill.

**Replica.** One copy of a pod. `orders` runs 2, `payments` runs 1 to 3 (set by *KEDA*), and everything else runs 1.

**Rollout.**
- **What it is:** a Deployment moving from one ReplicaSet to the next.
- **In this cluster:** `kubectl rollout status` waits for it, and `kubectl rollout restart` forces new pods, which is what `make local-reload` does. A rollout that cannot finish passes its *progress deadline* (180 s in the service chart) and Argo CD marks the Application *Degraded*.

**Sidecar.** A helper container next to the main one in the same pod. Examples: the NATS `reloader` and `promExporter`, and Grafana's dashboard loader.

**StatefulSet.**
- **What it is:** a workload for pods that need a stable name and their own disk.
- **In this cluster:** `postgres`, `nats`, `loki`, `tempo`, the Prometheus and Alertmanager instances, and Argo CD's application-controller. Pods get ordinal names (`postgres-0`) and a *PVC* each.

---

## 4. Configuration and secrets

**ConfigMap.**
- **What it is:** non-secret configuration stored as an object and mounted as files or env vars.
- **In this cluster:** `postgres-init` (creates the three databases), `nats-config`, and the Grafana dashboard ConfigMaps labelled `grafana_dashboard: "1"`.

**Downward API.**
- **What it is:** a way to expose pod facts (name, namespace) to the container as env vars.
- **In this cluster:** the service chart uses it for `POD_NAME`/`POD_NAMESPACE`, which feed `OTEL_RESOURCE_ATTRIBUTES`.

**Environment variable.**
- **What it is:** how the Go services are configured.
- **In this cluster:** `DATABASE_URL`, `NATS_URL`, `PAYMENT_FAILURE_RATE`, `OTEL_EXPORTER_OTLP_ENDPOINT`… Set in `deploy/local/values/<service>.yaml`.

**`$(VAR)` expansion.**
- **What it is:** Kubernetes substitutes an earlier env var inside a later one.
- **In this cluster:** `DATABASE_URL` uses `$(POSTGRES_PASSWORD)`, which comes from a *Secret*. That is why `secretEnv` is rendered first.

**Secret.**
- **What it is:** like a ConfigMap, for sensitive values (base64-encoded, not encrypted).
- **In this cluster:**
  - `postgres` (in `platform` and `shop`) and `grafana-admin` (in `observability`) are generated by `scripts/local-up.sh` and never stored in Git.
  - `argocd-initial-admin-secret` is generated by Argo CD.
  - `sh.helm.release.v1.*` Secrets are *Helm*'s release records.

---

## 5. Networking and the way in

**ClusterIP.**
- **What it is:** the default *Service* type: a virtual IP reachable only inside the cluster.
- **In this cluster:** every Service except the Envoy proxy's.

**DNS name of a Service.**
- **What it is:** `<service>.<namespace>.svc.cluster.local`, or the short form `<service>.<namespace>`.
- **In this cluster:** `nats.platform.svc.cluster.local:4222`, `orders.shop:8080`.

**EndpointSlice.** The list of pod IPs behind a Service. A pod appears in it only while it is *Ready* (`kubectl get endpointslices`).

**Envoy Gateway.**
- **What it is:** a controller that implements the *Gateway API* by running *Envoy proxy* pods.
- **In this cluster:** Deployment `envoy-gateway` in `envoy-gateway-system` ([ADR 0007](adr/0007-gateway-api-envoy-gateway.md)).

**Envoy proxy.**
- **What it is:** the data-plane pod that actually receives HTTP traffic and forwards it.
- **In this cluster:** Deployment `envoy-shop-shop-…`, exposed as a *NodePort*.

**EnvoyProxy (CRD).** Envoy Gateway's settings for its proxy. Here it makes the proxy Service a NodePort on port 30080.

**Gateway.**
- **What it is:** a Gateway API object describing a listener (port, protocol).
- **In this cluster:** `shop` in namespace `shop`, HTTP on port 80.

**Gateway API.** The successor of *Ingress* for routing external traffic: *GatewayClass* → *Gateway* → *HTTPRoute*.

**GatewayClass.** Says which controller implements Gateways. Here `eg`, which is Envoy Gateway.

**Headless Service.**
- **What it is:** a Service without a virtual IP. Its DNS returns the pod IPs directly.
- **In this cluster:** StatefulSets use one to give each pod a stable name (`postgres-headless`, `nats-headless`, `loki-headless`, `tempo-headless`).

**HTTPRoute.**
- **What it is:** a rule that maps paths on a Gateway to a backend Service.
- **In this cluster:** `orders` sends `PathPrefix /orders` to Service `orders:8080`. That is the only route, so `/healthz` returns 404 from outside.

**Ingress.** The older, simpler routing API. Not used here: ingress-nginx is retired, and the Gateway API replaces it.

**LoadBalancer.** A Service type that asks the cloud for an external IP. Not used on kind; GKE uses one through its own Gateway.

**NetworkPolicy.**
- **What it is:** a firewall rule for pods, selected by labels. With no policy, all traffic is allowed. Once a policy selects a pod for a direction, only what is listed is allowed.
- **In this cluster:** 23 policies in `deploy/local/policies/`, deployed by Argo CD. The traffic matrix is in [ADR 0009](adr/0009-network-policies-and-pod-security.md).

**Default-deny.** A *NetworkPolicy* that selects every pod and allows nothing. The explicit allows are layered on top of it.

**Egress / ingress (traffic).** Outgoing and incoming connections of a pod. `shop` and `platform` deny both by default; `observability`, `argocd` and `keda` deny only ingress.

**NodePort.**
- **What it is:** a Service type that opens the same port on every node.
- **In this cluster:** only the Envoy proxy, on 30080. kind maps it to `127.0.0.1:8080` on the Mac.

**Port-forward (`kubectl port-forward`).**
- **What it is:** a tunnel from your machine to a pod or Service, through the API server and kubelet.
- **In this cluster:** how Grafana, Prometheus, Alertmanager, Argo CD and Mailpit are reached (`make grafana`, `make prom`, `make alerts`, `make argocd`). On kindnet it bypasses NetworkPolicies.

**Service.**
- **What it is:** a stable name and IP in front of a set of pods, chosen by a label selector.
- **In this cluster:** every service and platform component has one.

---

## 6. Storage

**emptyDir.**
- **What it is:** a scratch volume that lives as long as the pod.
- **In this cluster:** gives writable paths to containers whose root filesystem is read-only, for example Mailpit's database (with a `sizeLimit`) and Loki's data.

**local-path provisioner.**
- **What it is:** kind's storage driver. It creates PersistentVolumes as directories on the node.
- **In this cluster:** Deployment in `local-path-storage`.

**PersistentVolume (PV).** A piece of storage. Here each one is created automatically by the *local-path provisioner*.

**PersistentVolumeClaim (PVC).**
- **What it is:** a pod's request for storage, bound to a *PV*.
- **In this cluster:** `data-postgres-0` and `nats-js-nats-0`, 1 GiB each. They survive a pod delete but not `make local-down`.

**StorageClass.** Says how PVs are made. Here `standard` (default), backed by `rancher.io/local-path`.

**volumeClaimTemplates.** The part of a StatefulSet that creates one PVC per pod.

---

## 7. Health, resources and scheduling

**Liveness probe.**
- **What it is:** "is the process stuck?" If it fails, the kubelet restarts the container.
- **In this cluster:** `GET /healthz` on the services.

**preStop hook.**
- **What it is:** a command run before a container is stopped.
- **In this cluster:** the services sleep 5 s so the pod leaves the *EndpointSlice* before it stops serving.

**Probe.** A health check the kubelet runs: *startup*, *liveness* or *readiness*.

**QoS class.**
- **What it is:** Kubernetes' priority when memory runs out: `Guaranteed`, `Burstable` or `BestEffort`.
- **In this cluster:** pods are `Burstable` (requests lower than limits).

**Readiness probe.**
- **What it is:** "can it take traffic now?" If it fails, the pod is removed from its Service but not restarted.
- **In this cluster:** `GET /readyz` checks Postgres and NATS. Scale NATS to 0 and `orders` goes NotReady.

**Ready.** A pod whose readiness probe passes. Only Ready pods receive Service traffic.

**Requests and limits.**
- **What they are:** a *request* is what the scheduler reserves for a container; a *limit* is the most it may use. Over the CPU limit it is throttled; over the memory limit it is killed (OOMKilled).
- **In this cluster:** every container has both, and the whole cluster stays under 6 GB.

**Restart count.** How many times a container has been restarted. It is the first thing to check when something misbehaves (`kubectl get pods`).

**Startup probe.**
- **What it is:** gives a slow-starting container time before liveness starts.
- **In this cluster:** up to 2 minutes for the services, which wait for Postgres and NATS before opening their HTTP port.

**terminationGracePeriodSeconds.** How long a pod gets to stop after SIGTERM before it is killed. 30 s here.

---

## 8. Security

**automountServiceAccountToken.**
- **What it is:** whether the pod gets a token for the Kubernetes API mounted at `/var/run/secrets/kubernetes.io`.
- **In this cluster:** set to `false` for the services, Postgres, Mailpit and NATS. None of them call the API.

**baseline (Pod Security level).** Blocks the clearly dangerous settings (privileged, host network or paths) but allows root. It is used where third-party charts cannot meet `restricted` yet.

**Capabilities.**
- **What they are:** fine-grained root powers in Linux.
- **In this cluster:** every hardened container drops `ALL`.

**Distroless image.**
- **What it is:** a base image with no shell or package manager.
- **In this cluster:** the Go services run on `gcr.io/distroless/static-debian12:nonroot` as uid 65532.

**gitleaks.**
- **What it is:** a scanner that looks for secrets in Git history.
- **In this cluster:** `make secrets-scan`, and the `secrets` job in CI.

**Pod Security Admission (PSA).**
- **What it is:** a built-in check that rejects pods that break a namespace's *Pod Security Standard*.
- **In this cluster:** set by namespace labels `pod-security.kubernetes.io/{enforce,warn,audit}` pinned to `v1.37`. Tested by `make policy-test`.

**Pod Security Standards.** Three levels: `privileged`, `baseline` and `restricted`.

**RBAC (Role-Based Access Control).**
- **What it is:** who may do what through the API: Role, ClusterRole and their bindings.
- **In this cluster:** the services have no RBAC permissions at all. Operators and Argo CD have their own, installed by their charts.

**readOnlyRootFilesystem.** A container cannot write to its image's filesystem; writable paths come from *emptyDir* volumes. Set on every hardened container.

**restricted (Pod Security level).**
- **What it is:** the strict level. It requires non-root, no privilege escalation, all capabilities dropped and a seccomp profile.
- **In this cluster:** enforced in `shop`, `platform` and `keda`.

**runAsNonRoot / runAsUser / fsGroup.**
- **What they are:** run the container as a non-root user id, and own mounted volumes with a given group.
- **In this cluster:** the services run as 65532 and Postgres as 70 with `fsGroup: 70`.

**seccomp (RuntimeDefault).** A kernel filter on which system calls a container may make. `RuntimeDefault` is the runtime's safe default profile.

**securityContext.** The pod- or container-level block that holds all of the above settings.

**ServiceAccount.**
- **What it is:** the identity a pod uses to talk to the API.
- **In this cluster:** one per service, with no permissions and no token.

**Trivy.**
- **What it is:** an image vulnerability scanner.
- **In this cluster:** CI fails on fixable HIGH or CRITICAL findings (`--ignore-unfixed`).

---

## 9. Packaging and deployment

**Application (Argo CD).**
- **What it is:** a CRD that says "keep this path of this Git repo, at this revision, deployed into this namespace".
- **In this cluster:** eight of them: `root`, the five `svc-*`, `saga-observability` and `policies`.

**App-of-apps.**
- **What it is:** a parent Application whose content is more Applications.
- **In this cluster:** `deploy/argocd/root.yaml` points to the chart `deploy/argocd/apps`, which renders the seven children.

**Argo CD.**
- **What it is:** a GitOps controller that runs in the cluster, reads Git and applies what it finds.
- **In this cluster:** namespace `argocd`, reached with `make argocd` ([ADR 0010](adr/0010-gitops-pull-model.md)).

**`ARGOCD_REVISION`.**
- **What it is:** the Git branch Argo CD follows, set when `make local-up` runs. The default is `main`.
- **In this cluster:** while a PR is open, use `ARGOCD_REVISION=<branch> make local-up`.

**Bootstrap vs workload layer.**
- **Bootstrap:** what `scripts/local-up.sh` installs: the cluster, namespaces, Secrets, platform and observability charts, and Argo CD itself.
- **Workload:** what Argo CD owns: the services, `saga-observability` and the policies.

**Chart (Helm chart).**
- **What it is:** a package of Kubernetes templates plus default values.
- **In this cluster:** `charts/service` (one generic chart for all five Go services, [ADR 0006](adr/0006-generic-helm-chart.md)) and `charts/saga-observability` (the dashboard and alert rules). The upstream charts are NATS, kube-prometheus-stack, Tempo, Loki, OTel Collector, Envoy Gateway, metrics-server, KEDA and Argo CD.

**GitOps.** Git is the source of truth for what runs, and a controller in the cluster pulls changes from it. Nobody runs `kubectl apply` by hand.

**Helm.**
- **What it is:** the Kubernetes package manager. It renders a chart with values and installs it as a *release*.
- **In this cluster:** used by `local-up.sh` for the bootstrap layer, and by Argo CD to render the workload charts.

**Helm release.** One installed instance of a chart, recorded as `sh.helm.release.v1.<name>.vN` Secrets.

**Idempotent.** Running it again changes nothing. `make local-up` is idempotent, as are the policy files and the tag-bump script.

**Prune.** Argo CD deletes objects that are no longer in Git.

**Pull vs push deploy.** In a push deploy, CI runs `kubectl` or `helm` against the cluster. In a pull deploy (used here), the cluster pulls from Git, and CI never holds cluster credentials.

**Self-heal.** Argo CD reverts manual changes to the objects it manages. Here it restored a scaled-down `orders` in about 2 s.

**Sync / Synced / OutOfSync.** *Sync* applies Git to the cluster. *Synced* means they match; *OutOfSync* means they differ.

**Health (Healthy / Progressing / Degraded).** Argo CD's view of whether the synced objects actually work. For example, a rollout stuck on a missing image stays *Progressing* and becomes *Degraded* after the progress deadline.

**Values file.**
- **What it is:** the settings passed to a chart.
- **In this cluster:** `deploy/local/values/<service>.yaml` for the services, and `deploy/local/values/<component>.yaml` for the upstream charts.

---

## 10. Messaging and the saga

**At-least-once delivery.**
- **What it is:** every message is delivered one or more times, never zero. Handlers must therefore be *idempotent*.
- **In this cluster:** [ADR 0003](adr/0003-at-least-once-idempotency-no-outbox.md).

**Choreography.**
- **What it is:** each service reacts to the others' events, and no central coordinator exists.
- **In this cluster:** [ADR 0002](adr/0002-nats-jetstream-choreography.md).

**Compensation.** An action that undoes an earlier step. When a payment fails, `inventory` releases the reserved stock.

**Consumer (durable).**
- **What it is:** a named JetStream subscription that remembers what it has processed.
- **In this cluster:** one per service and subject group. Its *pending* count is the consumer lag on the dashboard.

**Deterministic event ID.**
- **What it is:** an ID derived from the order ID and the subject (UUIDv5).
- **In this cluster:** republishing the same event gives the same ID, and JetStream drops the duplicate (`Nats-Msg-Id`).

**DLQ (dead-letter queue).**
- **What it is:** where a message goes after 5 failed deliveries, or on a permanent error, for example an `orders.created` event with more than 20 items or a quantity outside 1 to 100.
- **In this cluster:** stream `DLQ`, subjects `dlq.<durable>.<subject>` (`make local-dlq`).

**Event / subject.**
- **What they are:** a fact that happened, published on a subject that doubles as its type.
- **In this cluster:** `orders.created`, `inventory.reserved`, `payments.failed`…

**Idempotent handler.** Processing the same message twice has the same effect as processing it once. The handler stores its outcome and, on redelivery, republishes it.

**JetStream.** NATS's persistence layer: *streams* store messages and *consumers* track delivery. Its data sits on the `nats-js-nats-0` PVC.

**Mailpit.**
- **What it is:** a fake mail server that catches email.
- **In this cluster:** `platform`; SMTP on 1025, UI on 8025. It receives both order emails and alert emails.

**NATS.**
- **What it is:** the message broker.
- **In this cluster:** StatefulSet `nats` in `platform`, port 4222. Its exporter serves metrics on 7777.

**Outbox (pattern).** Writing the event in the same database transaction as the state change, then publishing it. It is deliberately **not** used here; the *stuck-PENDING* alert covers the gap.

**Postgres.**
- **What it is:** the relational database.
- **In this cluster:** StatefulSet `postgres` in `platform`, with one logical database per service: `orders`, `inventory`, `payments` ([ADR 0004](adr/0004-database-per-service.md)).

**Saga.** A business process spread over several services, each committing locally and publishing an event. Here: order → reserve stock → charge → confirm or cancel.

**Stream.**
- **What it is:** a JetStream store for a set of subjects.
- **In this cluster:** `ORDERS`, `INVENTORY` and `PAYMENTS`, capped at 200 MiB each, and `DLQ`, capped at 100 MiB. Messages are kept for at most 7 days, and a full stream discards the oldest ones. The caps were added after the store filled up on day 6 and every publish failed.

**The five services:**
- `orders`: the HTTP API, which also closes the saga;
- `inventory`: reserves and releases stock;
- `payments`: a simulated charge;
- `notifications`: sends the emails;
- `loadgen`: generates constant traffic.

---

## 11. Observability

**Alert / alerting rule.**
- **What it is:** a PromQL condition that, once true for a while, fires.
- **In this cluster:** `PaymentErrorRateHigh`, `EventsDeadLettered`, `OrdersStuckPending`, `SagaRolloutStuck`, `NatsJetStreamStorageHigh`, `SagaSLOFastBurn` and `SagaSLOSlowBurn`, in `charts/saga-observability/rules/saga.rules.yaml`.

**Alertmanager.**
- **What it is:** receives firing alerts, groups them and routes them.
- **In this cluster:** alerts labelled `team: saga` go to Mailpit; all others go to a null receiver (`make alerts`).

**Burn rate.**
- **What it is:** how fast the *error budget* is being spent, relative to the allowed pace.
- **In this cluster:** the SLO alerts use two windows each: 1 h and 5 m at 14.4×, and 6 h and 30 m at 6×.

**Cardinality.**
- **What it is:** the number of distinct label combinations of a metric.
- **In this cluster:** kept bounded on purpose: no order IDs in metric labels, and `server.address` fixed to `orders`.

**Counter / gauge / histogram.**
- **Counter:** only goes up (`saga_orders_created_total`).
- **Gauge:** goes up and down (`saga_orders_stuck_pending`).
- **Histogram:** counts values into buckets (`saga_order_duration_seconds_bucket`, with a bucket at 5 s for the SLO).

**Error budget.** The failures an SLO allows. 99 % means 1 % of orders may take longer than 5 s.

**Exporter.** A component that exposes metrics in Prometheus format: the NATS exporter, kube-state-metrics, and the OTel Collector's `prometheus` exporter on 8889.

**Grafana.**
- **What it is:** dashboards and data exploration.
- **In this cluster:** the "Order saga" dashboard, plus data sources for Prometheus, Tempo and Loki (`make grafana`).

**kube-prometheus-stack (kps).** The Helm chart that installs the Prometheus Operator, Prometheus, Alertmanager, Grafana and kube-state-metrics, with default rules.

**kube-state-metrics.** Turns Kubernetes object state (replicas, pod phases…) into metrics.

**Log / structured log.** One JSON line per event, with `order_id`, `trace_id` and `span_id`. Logs go both to stdout and to *Loki* over *OTLP*.

**LogQL.** Loki's query language, for example `{service_name="orders"} | trace_id="…"`.

**Loki.** The log store. StatefulSet `loki` in `observability`.

**Metric.** A number over time with labels, stored in *Prometheus*.

**OpenTelemetry (OTel).**
- **What it is:** the vendor-neutral standard and SDK for traces, metrics and logs.
- **In this cluster:** the services use it in `internal/platform/telemetry`.

**OTel Collector.**
- **What it is:** a pipeline that receives telemetry and forwards it.
- **In this cluster:** traces go to Tempo, logs to Loki, and metrics are exposed for Prometheus. Swapping its exporters is how the same code would send to Google Cloud instead ([ADR 0008](adr/0008-observability-stack.md)).

**OTLP.** The OpenTelemetry wire protocol. The services push it over HTTP to `otel-collector.observability:4318`.

**PodMonitor / ServiceMonitor.**
- **What they are:** CRDs that tell Prometheus what to scrape, selecting pods or Services by label.
- **In this cluster:** `nats` (PodMonitor) and `otel-collector` (ServiceMonitor), among others.

**Prometheus.**
- **What it is:** the metrics database. It scrapes targets every few seconds and evaluates rules.
- **In this cluster:** retention of 6 h (`make prom`).

**Prometheus Operator.**
- **What it is:** a controller that runs Prometheus and Alertmanager from CRDs.
- **In this cluster:** Deployment `kps-operator`. Its admission webhook needs the extra NetworkPolicy allow on port 10250.

**PrometheusRule.** A CRD carrying alerting and recording rules. `saga-observability` holds ours.

**PromQL.** Prometheus's query language, for example `sum(rate(saga_orders_created_total[5m]))`.

**`promq`.** A shell helper defined in the day-3 tour that runs a PromQL query through `make prom`.

**`rate()`.** The per-second increase of a counter over a window. Use it on counters; never graph a raw counter.

**Recording rule.** A precomputed PromQL result stored as a new series, for example `saga:slo_good_ratio:rate1h`.

**Scrape.** Prometheus fetching a target's `/metrics` endpoint.

**SLI / SLO.**
- **SLI** (indicator): the measured ratio of orders that reach a final state within 5 s.
- **SLO** (objective): the target for that SLI, here 99 %.

**Span / trace / context propagation.**
- **Span:** one timed operation.
- **Trace:** the tree of spans for one request.
- **Context propagation:** carries the trace across processes. Here it travels in the `traceparent` header, both over HTTP and inside NATS message headers.

**Tempo.**
- **What it is:** the trace store.
- **In this cluster:** StatefulSet `tempo`. Query it with TraceQL, for example `{ span.order.id = "…" }`.

---

## 12. CI and supply chain

**actionlint.** A linter for GitHub Actions workflow files (`make ci-local`).

**Concurrency group.** A GitHub Actions setting that queues or cancels overlapping runs. Releases queue, and are never cancelled mid-run.

**GHCR (GitHub Container Registry).** Where release images are pushed (`ghcr.io/jmmorell/k8s-order-saga/<service>`). The packages must be public for kind to pull them.

**GitHub Actions.**
- **What it is:** GitHub's CI.
- **In this cluster:**
  - `ci.yml` runs on every push: lint, race tests, chart and rule tests, the secret scan, the Terraform check, actionlint and the bump test.
  - `release.yml` runs build and scan on PRs. On manual dispatch it also pushes the images and commits the tag.

**Image tag bump.** The release job runs `scripts/bump-image-tag.sh <short-sha>` and commits the new `image.tag` to `main`, and Argo CD rolls it out. The tag `dev` means "built locally by `local-up`".

**Multi-arch image.** One image name that serves both `linux/amd64` and `linux/arm64` (Apple Silicon), built with Docker Buildx.

**Pinning (by SHA or digest).** Referring to an action or image by its immutable hash instead of a movable tag, so it cannot change under you.

**`workflow_dispatch`.** A manually triggered GitHub Actions run: `gh workflow run release.yml --ref main`.

---

## 13. Tooling and commands

**`kubectl`.**
- **What it is:** the Kubernetes CLI.
- **Useful commands here:** `get`, `describe`, `logs`, `exec`, `top`, `rollout`, `port-forward`, `scale`, and `--dry-run=server` (asks the API server to validate without saving).

**Make targets** (in `Makefile`):

| Area | Targets |
|---|---|
| Compose | `up`, `down`, `smoke`, `logs`, `order`, `dlq` |
| Code and tests | `test`, `lint`, `chart-test`, `rules-test`, `secrets-scan`, `ci-local` |
| kind cluster | `local-up`, `local-down`, `local-status`, `local-smoke`, `local-reload`, `local-dlq` |
| UIs | `grafana`, `prom`, `alerts`, `argocd` |
| Checks on the running cluster | `obs-check`, `policy-test` |
| Failure drills (day 6) | `drill-image`, `drill-evidence` |
| Docs | `diagrams`, `diagrams-check` |
| GKE and Terraform (day 5) | `tf-check`, `gcp-up`, `gcp-smoke`, `gcp-policy-test`, `gcp-evidence`, `gcp-down` |

**Smoke test.** A quick end-to-end check: one confirmed and one cancelled order, plus their emails. Prints `SMOKE OK`.

**Docker Compose.** The day-1 way to run the same services without Kubernetes (`make up`). It shares host port 8080 with the kind cluster, so never run both at once.

---

## 14. Google Cloud and Terraform

Day 5 (see [ADR 0011](adr/0011-gcp-gke-cloud-sql.md) and the [day-5 tour](day5-tour.md)). These exist only during a `make gcp-up` run.

**Budget alert.**
- **What it is:** a billing rule that emails you when spending reaches a share of an amount. It does not stop anything.
- **In this project:** 20 EUR, thresholds 50, 90 and 100 %, created by hand.

**Cloud SQL.**
- **What it is:** Google's managed PostgreSQL: Google runs, patches and stores the server.
- **In this project:** one `db-f1-micro` instance, Postgres 17, with the databases `orders`, `inventory` and `payments` and the user `saga`. Public IP, no authorized networks. Defined in `infra/gcp/cloudsql.tf`.

**Cloud SQL Auth Proxy.**
- **What it is:** a small program that opens an encrypted, IAM-authorised connection to a Cloud SQL instance and listens locally.
- **In this project:** a *native sidecar* of `orders`, `inventory` and `payments`, listening on `127.0.0.1:5432`. The chart's `cloudSqlProxy` values switch it on.

**Dataplane V2.** GKE's network layer, based on Cilium. It enforces *NetworkPolicy* on GKE (kindnet does on kind). Set by `datapath_provider = "ADVANCED_DATAPATH"`.

**GCS (Google Cloud Storage) bucket.**
- **What it is:** object storage; a bucket is a named container for files.
- **In this project:** holds the Terraform state, private and with *versioning* on. Its name is `TF_STATE_BUCKET`.

**GKE (Google Kubernetes Engine).** Google's managed Kubernetes. *Standard* mode lets you choose the nodes; *zonal* means one zone, so one control plane and no zone redundancy. Here: cluster `order-saga` in `europe-west1-b`.

**GKE Gateway.**
- **What it is:** the *Gateway API* implemented by GKE: a `Gateway` of a Google class creates a Google Cloud load balancer.
- **In this project:** class `gke-l7-global-external-managed`, Gateway `shop`, HTTP port 80, plus a `HealthCheckPolicy` pointing the load balancer's health check at `/healthz` on 8080 (`deploy/gcp/gateway/`). The load-balancer resources it creates are not in Terraform state, so `make gcp-down` deletes the Gateway first.

**HealthCheckPolicy.** A GKE custom resource (`networking.gke.io`) that sets the load balancer's health check for a Service. Without it the check requests `/`, which `orders` answers with 404.

**NEG (network endpoint group).** A group of pod IPs the Google load balancer sends traffic to directly, instead of through node ports. The Gateway controller creates them.

**Native sidecar.** An entry in a pod's `initContainers` with `restartPolicy: Always`: it starts before the main containers, keeps running beside them and stops after them. Used for the *Cloud SQL Auth Proxy*.

**Overlay (values overlay).** A second values file layered on a base one. `deploy/gcp/values/<svc>.yaml` is added after `deploy/local/values/<svc>.yaml` on GKE only, so the CI tag bump (which edits only the local files) reaches both clusters.

**Principal (IAM).** Who a permission is granted to. Here, a Kubernetes ServiceAccount named directly as `principal://iam.googleapis.com/.../subject/ns/shop/sa/<svc>`, granted `roles/cloudsql.client`.

**Remote state.** Terraform's state file stored in shared storage (here a *GCS bucket*) instead of on one laptop. It holds the database password, so it is private.

**Spot nodes.** VMs sold at a large discount that Google may reclaim at any time. The three nodes of the pool are spot.

**Terraform.**
- **What it is:** a tool that makes real infrastructure match files that describe it, and records what it created in a *state* file.
- **In this project:** the module `infra/gcp/` (VPC, GKE, Cloud SQL, IAM), checked offline by `make tf-check` and applied by `make gcp-up`. `make gcp-down` runs `terraform destroy`.

**Versioning (bucket).** The bucket keeps every older copy of an object, so a corrupted Terraform state can be restored.

**Workload Identity (Federation for GKE).**
- **What it is:** lets a pod act as a Google identity with no key file. The pod asks the node's GKE metadata server, which answers with a short-lived token for the pod's Kubernetes ServiceAccount; IAM roles can be granted to that ServiceAccount directly.
- **In this project:** pool `<project>.svc.id.goog`; the proxy gets its credentials this way even though the ServiceAccount token is not mounted. `egress-cloudsql` lets it reach the metadata server (`169.254.169.252:988`).

---

## 15. Failure drills and autoscaling

**Postmortem.**
- **What it is:** a written account of an incident, made afterwards: summary, impact, timeline, detection, root cause, resolution, what went well or badly, and follow-ups.
- **In this project:** `docs/postmortems/NNNN-<title>.md`, following `docs/postmortems/TEMPLATE.md`. None is written yet: the evidence and notes of the drills are in `docs/evidence/drills/`. Every time and number in one comes from `docs/evidence/drills/<drill>/` or `git log`; what is missing is written `TODO(author)`. See the [day-6 tour](day6-tour.md).

**Blameless.** A style of postmortem that describes what the system and the process did, not who made a mistake. The fix is then a change to the system (a check, an alert, a runbook), not to a person.

**MTTD / MTTR.** Mean time to detect: the time the alert is FIRING (Prometheus `activeAt` plus the rule's `for`; the email is later because of Alertmanager grouping) minus the time Argo CD synced the break commit. Mean time to recover: the time the workload is healthy again (Argo CD `Healthy`, SLO back or rollout complete, from the evidence) minus the revert push time. In the drills each is measured once, from the evidence and the author's notes.

**Progress deadline (`progressDeadlineSeconds`).**
- **What it is:** how long a Deployment's rollout may go without progress before Kubernetes sets `Progressing=False` with reason `ProgressDeadlineExceeded`. It does not stop or undo the rollout; the old pods keep serving.
- **In this cluster:** 180 seconds, a chart value (`charts/service/values.yaml`). The alert `SagaRolloutStuck` fires one minute after the condition appears, and Argo CD shows the Application `Degraded`.

**KEDA.**
- **What it is:** Kubernetes Event-driven Autoscaling, an add-on that scales Deployments on the state of an external system (a queue, a stream) rather than on CPU. It creates and drives a HorizontalPodAutoscaler from a ScaledObject.
- **In this cluster:** installed in the namespace `keda` by `make local-up` (version in `deploy/local/versions.env`); it scales `payments` only. [ADR 0012](adr/0012-keda-autoscaling-on-nats-lag.md).

**ScaledObject.**
- **What it is:** the KEDA custom resource that names a Deployment, its minimum and maximum replicas, a polling interval and one or more triggers.
- **In this cluster:** `payments` in `shop`: 1 to 3 replicas, polled every 10 seconds, trigger `nats-jetstream` on the consumer `payments` of the stream `INVENTORY` with a lag threshold of 10. Rendered by `charts/service/templates/scaledobject.yaml` from the `keda` block of `deploy/local/values/payments.yaml`. KEDA creates the HPA `keda-hpa-payments`; the Deployment has no `replicas`, so Argo CD does not fight the autoscaler.

**Consumer lag.** The number of messages a JetStream stream holds for a durable consumer that it has not yet processed (the consumer's *pending* count). It is the number KEDA scales on: at 10 per replica, `payments` adds replicas. Scale-down is slow because the HPA's default stabilisation window keeps the highest recommendation of the last 300 seconds.

**Toleration (`node.kubernetes.io/unreachable`).** Lets a pod stay on a node that carries a matching taint. Kubernetes adds a 300-second toleration for the `not-ready` and `unreachable` taints to every pod, so when a node is lost its pods are evicted only after five minutes. A StatefulSet pod whose volume is pinned to that node cannot be replaced elsewhere. See the node-loss drill in the [day-6 tour](day6-tour.md).
