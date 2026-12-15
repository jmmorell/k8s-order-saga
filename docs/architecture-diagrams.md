# Architecture diagrams

Diagrams of the local `order-saga` cluster: what runs where, who talks to whom, and how a commit becomes a running pod. They are Mermaid, so GitHub renders them in place. Terms are defined in the [technical glossary](technical_glossary.md); the decisions behind them are in the [ADRs](adr/).

This file is the source. `make diagrams` extracts each diagram to `docs/diagrams/NN-<name>.mmd` and rebuilds `docs/diagrams/index.html`, a viewer with pan, zoom, fullscreen, dark mode and SVG download: open it in a browser (it loads Mermaid from a CDN). `make diagrams-check` fails if those files are out of date.

## Contents

1. [Cluster overview](#1-cluster-overview)
2. [The way in: from the Mac to `orders`](#2-the-way-in-from-the-mac-to-orders)
3. [Saga: the order flow](#3-saga-the-order-flow)
4. [Event topology: streams and consumers](#4-event-topology-streams-and-consumers)
5. [Order states](#5-order-states)
6. [Runtime dependencies of the services](#6-runtime-dependencies-of-the-services)
7. [Telemetry pipeline](#7-telemetry-pipeline)
8. [Allowed traffic (NetworkPolicies)](#8-allowed-traffic-networkpolicies)
9. [Bootstrap: what `make local-up` installs, in order](#9-bootstrap-what-make-local-up-installs-in-order)
10. [GitOps: the Argo CD app-of-apps](#10-gitops-the-argo-cd-app-of-apps)
11. [Release path: from a commit to a rollout](#11-release-path-from-a-commit-to-a-rollout)
12. [GCP deployment: GKE and Cloud SQL](#12-gcp-deployment-gke-and-cloud-sql)

---

## 1. Cluster overview

One kind cluster, `order-saga`, with three nodes (Docker containers in OrbStack), and the namespaces with what lives in each. Pods are scheduled on either worker; the node is not fixed.

```mermaid
flowchart TB
    subgraph nodes["Nodes"]
        direction LR
        cp["order-saga-control-plane<br/>API server, etcd, scheduler,<br/>controller manager"]
        w1["order-saga-worker"]
        w2["order-saga-worker2"]
        cp ~~~ w1 ~~~ w2
    end

    subgraph shop["shop"]
        orders["orders ×2"]
        inventory["inventory"]
        payments["payments ×1-3<br/>(KEDA)"]
        notifications["notifications"]
        loadgen["loadgen"]
        gw["Gateway shop<br/>HTTPRoute orders"]
        orders ~~~ notifications
        inventory ~~~ loadgen
        payments ~~~ gw
    end

    subgraph platform["platform"]
        nats[("NATS JetStream")]
        pg[("Postgres<br/>orders · inventory · payments")]
        mailpit["Mailpit"]
    end

    subgraph obs["observability"]
        otel["OTel Collector"]
        prom["Prometheus"]
        am["Alertmanager"]
        grafana["Grafana"]
        tempo[("Tempo")]
        loki[("Loki")]
        ksm["kube-state-metrics"]
        op["Prometheus Operator"]
        otel ~~~ tempo
        prom ~~~ loki
        am ~~~ ksm
        grafana ~~~ op
    end

    subgraph argocd["argocd"]
        argo["Argo CD<br/>server, repo-server,<br/>application-controller"]
    end

    subgraph egs["envoy-gateway-system"]
        eg["envoy-gateway controller"]
        envoy["Envoy proxy<br/>NodePort 30080"]
        eg ~~~ envoy
    end

    subgraph keda["keda"]
        kedaop["KEDA operator,<br/>metrics API server,<br/>admission webhooks"]
    end

    subgraph ks["kube-system"]
        dns["CoreDNS"]
        kindnet["kindnet (CNI)"]
        kp["kube-proxy"]
        ms["metrics-server"]
        dns ~~~ kp
        kindnet ~~~ ms
    end

    %% Invisible links: they only lay the namespaces out in two columns.
    nodes ~~~ shop
    nodes ~~~ platform
    shop ~~~ obs
    platform ~~~ argocd
    obs ~~~ egs
    argocd ~~~ keda
    egs ~~~ ks
```

| Namespace | Pod Security | Network |
|---|---|---|
| `shop` | `restricted` | default-deny in and out |
| `platform` | `restricted` | default-deny in and out |
| `observability` | `baseline` | default-deny in |
| `argocd` | `baseline` | default-deny in |
| `keda` | `restricted` | default-deny in |
| `envoy-gateway-system` | `baseline` | open |
| `kube-system` | not set | open |

## 2. The way in: from the Mac to `orders`

Only `/orders` is routed. Grafana, Prometheus, Alertmanager, Argo CD and Mailpit are reached with `kubectl port-forward` (`make grafana`, `make prom`, `make alerts`, `make argocd`), which goes through the API server and kubelet rather than the Gateway.

```mermaid
flowchart LR
    user["curl / browser<br/>on the Mac"] -->|"127.0.0.1:8080"| map["kind port mapping"]
    map -->|"node port 30080"| envoy["Envoy proxy<br/>ns envoy-gateway-system"]
    envoy -->|"Gateway shop :80<br/>HTTPRoute PathPrefix /orders"| svc["Service orders:8080<br/>ns shop"]
    svc --> o1["orders pod"]
    svc --> o2["orders pod"]
    eg["envoy-gateway controller"] -.->|"programs from<br/>GatewayClass eg, Gateway, HTTPRoute, EnvoyProxy"| envoy
    loadgen["loadgen"] -->|"orders:8080<br/>inside the cluster"| svc
```

## 3. Saga: the order flow

Choreography over NATS: no service calls another; each reacts to events. The three outcomes, with the compensation when the payment fails.

```mermaid
sequenceDiagram
    autonumber
    actor C as Client
    participant O as orders
    participant N as NATS JetStream
    participant I as inventory
    participant P as payments
    participant NT as notifications
    participant M as Mailpit

    C->>O: POST /orders
    O->>O: insert order PENDING
    O->>N: orders.created
    O-->>C: 202 Accepted, order id
    N->>I: orders.created

    alt stock available
        I->>I: reserve stock
        I->>N: inventory.reserved
        N->>P: inventory.reserved
        alt charge accepted
            P->>N: payments.succeeded
            N->>O: payments.succeeded
            O->>O: PENDING to CONFIRMED
            O->>N: orders.confirmed
        else charge declined
            P->>N: payments.failed
            par close the order
                N->>O: payments.failed
                O->>O: PENDING to CANCELLED
                O->>N: orders.cancelled
            and compensate
                N->>I: payments.failed
                I->>I: release stock
                I->>N: inventory.released
            end
        end
    else out of stock
        I->>N: inventory.rejected
        N->>O: inventory.rejected
        O->>O: PENDING to CANCELLED
        O->>N: orders.cancelled
    end

    N->>NT: orders.confirmed or orders.cancelled
    NT->>M: email to the customer (SMTP 1025)
```

Delivery is at-least-once and every handler is idempotent: on a redelivery it republishes the outcome it stored the first time, and the deterministic event ID (`Nats-Msg-Id`) lets JetStream drop the duplicate ([ADR 0003](adr/0003-at-least-once-idempotency-no-outbox.md)).

## 4. Event topology: streams and consumers

Who publishes each subject, which stream stores it, and which durable consumer reads it. A message that fails 5 deliveries, or fails permanently, is copied to `dlq.<durable>.<subject>` in the `DLQ` stream.

```mermaid
flowchart LR
    subgraph pubs["Publishers"]
        po["orders"]
        pi["inventory"]
        pp["payments"]
    end

    subgraph js["NATS JetStream streams"]
        ORDERS[("ORDERS<br/>orders.*<br/>max 200 MiB")]
        INVENTORY[("INVENTORY<br/>inventory.*<br/>max 200 MiB")]
        PAYMENTS[("PAYMENTS<br/>payments.*<br/>max 200 MiB")]
        DLQ[("DLQ<br/>dlq.&gt;<br/>max 100 MiB")]
    end

    subgraph cons["Durable consumers"]
        ci["inventory"]
        cp["payments"]
        co["orders"]
        cn["notifications"]
    end

    po -->|"orders.created<br/>orders.confirmed<br/>orders.cancelled"| ORDERS
    pi -->|"inventory.reserved<br/>inventory.rejected<br/>inventory.released"| INVENTORY
    pp -->|"payments.succeeded<br/>payments.failed"| PAYMENTS

    ORDERS -->|"orders.created"| ci
    ORDERS -->|"orders.confirmed<br/>orders.cancelled"| cn
    INVENTORY -->|"inventory.reserved"| cp
    INVENTORY -->|"inventory.rejected"| co
    PAYMENTS -->|"payments.succeeded<br/>payments.failed"| co
    PAYMENTS -->|"payments.failed"| ci

    cons -.->|"after 5 failures<br/>or a permanent error"| DLQ
```

`inventory.released` has no consumer: it is the record that the compensation happened, visible in traces and in the INVENTORY stream.

Every stream keeps messages for at most 7 days and discards the oldest ones when it reaches its size cap. The caps add up to 700 MiB of the 1 GiB JetStream store, which leaves about 30 % as headroom: a full store makes every publish fail. `NatsJetStreamStorageHigh` fires at 80 %.

## 5. Order states

An order leaves `PENDING` exactly once. The `OrdersStuckPending` alert fires when orders stay `PENDING` for more than two minutes, the gap that the missing outbox leaves open.

```mermaid
stateDiagram-v2
    [*] --> PENDING: POST /orders and orders.created published
    PENDING --> CONFIRMED: payments.succeeded
    PENDING --> CANCELLED: inventory.rejected
    PENDING --> CANCELLED: payments.failed
    CONFIRMED --> [*]
    CANCELLED --> [*]
```

## 6. Runtime dependencies of the services

What each service needs to start and work. Each service owns its own database in the shared Postgres ([ADR 0004](adr/0004-database-per-service.md)); none reads another's.

```mermaid
flowchart LR
    subgraph shop["ns shop"]
        orders
        inventory
        payments
        notifications
        loadgen
    end

    subgraph platform["ns platform"]
        nats[("NATS :4222")]
        subgraph pg["Postgres :5432"]
            dbo[("db orders")]
            dbi[("db inventory")]
            dbp[("db payments")]
        end
        mailpit["Mailpit SMTP :1025"]
    end

    otel["OTel Collector :4318<br/>ns observability"]
    secret["Secret postgres<br/>(created by local-up.sh)"]
    keda["KEDA operator<br/>ns keda"]

    loadgen -->|"HTTP"| orders
    orders --> dbo
    inventory --> dbi
    payments --> dbp
    orders & inventory & payments & notifications --> nats
    notifications --> mailpit
    orders & inventory & payments & notifications & loadgen -->|"OTLP/HTTP"| otel
    secret -.-> orders & inventory & payments
    keda -->|"consumer lag<br/>monitor :8222"| nats
    keda -.->|"scales 1-3"| payments
```

Schema migrations run at startup from each service's embedded `migrations/` directory, so a service starts only once its database is reachable.

## 7. Telemetry pipeline

Every service sends traces, metrics and logs over OTLP/HTTP to one Collector, which fans them out. Grafana reads all three stores and links a trace to its logs by `trace_id`.

```mermaid
flowchart LR
    svcs["Five Go services<br/>OTel SDK + otelslog"] -->|"OTLP/HTTP :4318<br/>traces, metrics, logs"| otel["OTel Collector"]

    otel -->|"traces<br/>OTLP/gRPC :4317"| tempo[("Tempo")]
    otel -->|"logs<br/>OTLP/HTTP :3100/otlp"| loki[("Loki")]
    otel -->|"metrics exposed on :8889"| prom[("Prometheus")]

    natsx["NATS exporter :7777"] -->|"scraped"| prom
    kubelet["kubelet / cAdvisor"] -->|"scraped"| prom
    ksm["kube-state-metrics"] -->|"scraped"| prom

    rules["PrometheusRule saga<br/>alerts + SLO burn rates"] -.-> prom
    prom -->|"firing alerts"| am["Alertmanager"]
    am -->|"team: saga → SMTP 1025"| mailpit["Mailpit"]
    am -->|"everything else"| nullrcv["null receiver"]

    grafana["Grafana<br/>dashboard saga.json"] --> prom
    grafana --> tempo
    grafana --> loki
    tempo -.->|"logs for this span<br/>by trace_id"| loki
```

The trace context crosses NATS in the `traceparent` message header, so one trace covers the whole saga from `POST /orders` to the email ([ADR 0008](adr/0008-observability-stack.md)).

## 8. Allowed traffic (NetworkPolicies)

`shop` and `platform` deny everything in and out; these are the only flows allowed ([ADR 0009](adr/0009-network-policies-and-pod-security.md)). DNS to CoreDNS on port 53 is allowed for every pod in both namespaces and is left out to keep the diagram readable. `observability`, `argocd` and `keda` deny only ingress from outside their namespace.

```mermaid
flowchart LR
    subgraph egs["envoy-gateway-system"]
        envoy["Envoy proxy"]
    end

    subgraph shop["shop · default-deny"]
        orders
        inventory
        payments
        notifications
        loadgen
    end

    subgraph platform["platform · default-deny"]
        pg[("postgres")]
        nats[("nats")]
        natsx["nats exporter"]
        mailpit["mailpit"]
    end

    subgraph obs["observability · deny ingress"]
        otel["otel-collector"]
        prom["Prometheus"]
        am["Alertmanager"]
        op["Prometheus Operator"]
    end

    subgraph keda["keda · deny ingress"]
        kedaop["KEDA operator"]
        kedams["metrics API server"]
        kedawh["admission webhooks"]
    end

    api["API server<br/>host network"]

    envoy -->|"8080"| orders
    loadgen -->|"8080"| orders
    orders & inventory & payments -->|"5432"| pg
    orders & inventory & payments & notifications -->|"4222"| nats
    notifications -->|"1025"| mailpit
    shop -->|"4318"| otel
    prom -->|"7777"| natsx
    prom -->|"8889"| otel
    am -->|"1025"| mailpit
    api -->|"10250 webhooks"| op
    kedaop -->|"8222 monitor"| nats
    api -->|"6443 external metrics"| kedams
    api -->|"9443 webhooks"| kedawh
```

On kindnet, kubelet probes and `kubectl port-forward` bypass these policies; traffic from other nodes does not. `make policy-test` checks four allowed and ten denied flows from probe pods, and the two API-server flows into `keda` through the API server itself.

## 9. Bootstrap: what `make local-up` installs, in order

`scripts/local-up.sh` installs the platform with Helm and `kubectl apply`, then hands the workload to Argo CD. The order matters: CRDs (KEDA, Gateway API, Prometheus Operator, Argo CD) must exist before anything that uses them, and the namespaces must carry their Pod Security labels before any pod lands in them.

```mermaid
flowchart TD
    a["check_prereqs"] --> b["create_cluster<br/>kind, 3 nodes"]
    b --> c["check_no_helm_workload<br/>fails on releases left from days 2-3"]
    c --> d["apply_namespaces<br/>Pod Security labels"]
    d --> e["ensure_secrets<br/>postgres, grafana"]
    e --> f["install_platform<br/>postgres, mailpit (kubectl)<br/>nats (Helm)"]
    f --> kd["install_keda (Helm)<br/>operator, metrics API server,<br/>admission webhooks"]
    kd --> g["wait_platform"]
    g --> h["install_observability (Helm)<br/>metrics-server, kps, tempo,<br/>loki, otel-collector"]
    h --> i["install_gateway<br/>Envoy Gateway (Helm), Gateway API CRDs<br/>EnvoyProxy, GatewayClass,<br/>Gateway, HTTPRoute"]
    i --> j["build_and_load_images<br/>only services tagged dev"]
    j --> k["install_argocd (Helm)"]
    k --> l["apply_root_app<br/>revision = ARGOCD_REVISION, default main"]
    l --> m["wait_apps<br/>all Applications Synced + Healthy"]

    h -.->|"provides CRDs:<br/>ServiceMonitor, PrometheusRule"| ruleuse["saga-observability<br/>(synced by Argo CD)"]
    k -.->|"provides CRD:<br/>Application"| l
    kd -.->|"provides CRD:<br/>ScaledObject"| sp["svc-payments<br/>(synced by Argo CD)"]
```

`make local-reload` skips all of this: it rebuilds the `dev`-tagged images, loads them into kind and restarts their Deployments.

## 10. GitOps: the Argo CD app-of-apps

One `root` Application, applied by `local-up.sh`, renders the seven child Applications from `deploy/argocd/apps`. Every Application tracks the same repository and revision, syncs automatically, prunes and self-heals ([ADR 0010](adr/0010-gitops-pull-model.md)).

```mermaid
flowchart TD
    git[("GitHub<br/>jmmorell/k8s-order-saga<br/>revision: main or ARGOCD_REVISION")]

    root["Application root<br/>path deploy/argocd/apps"]

    subgraph children["Child Applications (ns argocd)"]
        so["svc-orders"]
        si["svc-inventory"]
        sp["svc-payments"]
        sn["svc-notifications"]
        sl["svc-loadgen"]
        sobs["saga-observability"]
        pol["policies"]
    end

    git -->|"pulled by repo-server"| root
    root --> so & si & sp & sn & sl & sobs & pol

    chart["charts/service<br/>+ deploy/local/values/&lt;svc&gt;.yaml"]
    so & si & sp & sn & sl -.-> chart
    chart -->|"Deployment, Service,<br/>ServiceAccount,<br/>ScaledObject (payments)"| shop["ns shop"]
    sobs -->|"charts/saga-observability<br/>PrometheusRule, dashboard"| obs["ns observability"]
    pol -->|"deploy/local/policies/*.yaml<br/>23 NetworkPolicies"| nss["shop, platform,<br/>observability, argocd, keda"]
```

What Argo CD does **not** own: the namespaces, the Secrets, the platform (NATS, Postgres, Mailpit), the observability stack, Envoy Gateway, KEDA and Argo CD itself. Those stay with `local-up.sh`.

## 11. Release path: from a commit to a rollout

A release is a manual decision from `main`. The workflow builds and scans the images, pushes them to GHCR and commits the new tag; Argo CD sees the commit and rolls it out. Rolling back is `git revert` of the bump commit.

```mermaid
sequenceDiagram
    autonumber
    actor Dev as Developer
    participant GH as GitHub (main)
    participant CI as ci.yml
    participant RL as release.yml
    participant GHCR as GHCR
    participant A as Argo CD
    participant K as kind cluster

    Dev->>GH: merge pull request
    GH->>CI: push to main
    CI->>CI: lint, test, charts, secrets,<br/>bump-script, terraform, actionlint
    Dev->>RL: gh workflow run release.yml --ref main
    loop each of the five services
        RL->>RL: build amd64 + arm64
        RL->>RL: Trivy: fail on fixable HIGH or CRITICAL
        RL->>GHCR: push image service:sha (7 hex)
    end
    RL->>GH: bump job commits tag in deploy/local/values [skip ci]
    A->>GH: poll (or Refresh in the UI)
    A->>A: svc-* OutOfSync, then sync
    A->>K: apply Deployments with the new tag
    K->>GHCR: pull images
    K->>K: rolling update, old pod kept until new is Ready
    Note over A,K: Synced + Healthy.<br/>A bad tag stays Progressing,<br/>Degraded after 180 s.<br/>Fix: git revert the bump and push.
```

## 12. GCP deployment: GKE and Cloud SQL

Day 5 runs the same workload once on Google Cloud. Terraform creates the infrastructure; `make gcp-up` installs the platform; Argo CD deploys the workload from Git, as on kind. The three database services reach Cloud SQL through an Auth Proxy sidecar that authenticates with Workload Identity. The Gateway and its load balancer are created by the GKE controller, not by Terraform, which is why `make gcp-down` deletes the Gateway before `terraform destroy`. Details: [ADR 0011](adr/0011-gcp-gke-cloud-sql.md).

```mermaid
flowchart TB
    tf["Terraform<br/>infra/gcp, state in GCS"]
    up["make gcp-up<br/>Helm, kubectl"]
    subgraph gcp["Google Cloud project"]
        vpc["VPC + subnet"]
        sql[("Cloud SQL<br/>Postgres 17")]
        iam["IAM: cloudsql.client<br/>for the 3 ServiceAccounts"]
        lb["Load balancer<br/>public IP :80"]
        subgraph gke["GKE zonal cluster, 3 spot nodes"]
            gw["Gateway shop<br/>+ HTTPRoute"]
            subgraph shop["ns shop"]
                orders["orders"]
                proxy["Auth Proxy sidecar<br/>127.0.0.1:5432"]
            end
            subgraph plat["ns platform, observability, argocd, keda"]
                nats["NATS, Mailpit,<br/>Prometheus, Grafana, Argo CD, KEDA"]
            end
            meta["GKE metadata server<br/>Workload Identity"]
        end
    end
    git["GitHub"]
    user["curl from the Internet"]

    tf -->|"creates"| vpc & sql & iam & gke
    up -->|"installs platform, gateway,<br/>root Application"| gke
    git -->|"Argo CD pulls"| shop
    user -->|"HTTP /orders"| lb
    lb -->|"NEG, health check /healthz"| gw
    gw --> orders
    orders --- proxy
    proxy -->|"token request"| meta
    meta -.->|"checked against"| iam
    proxy -->|"TLS, port 3307"| sql
```

The Gateway controller also creates the forwarding rule, backend services and NEGs behind `lb`; Terraform does not know them. The proxy sidecar exists on `inventory` and `payments` too. NetworkPolicy `egress-cloudsql` allows the sidecars out to Cloud SQL (3307), the Admin API (443) and the metadata server; `orders-ingress` admits Google's load-balancer and health-check ranges.
