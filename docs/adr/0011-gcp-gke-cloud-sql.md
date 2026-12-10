# ADR 0011: One-off run on GKE with Cloud SQL, created by Terraform

## Status

Accepted

## Context

Everything so far runs on kind. Day 5 runs the same chart, policies and GitOps flow once on GKE with a managed Postgres, to show the cloud-specific parts: Workload Identity, the Cloud SQL Auth Proxy, a cloud load balancer. The run is a one-off: `make gcp-up`, evidence, `make gcp-down`. Terraform creates the cluster, the database and their IAM; Argo CD still deploys the workload (ADR 0010). Nothing project-specific is committed: the project ID and the state bucket come from the environment.

## Decision

### Cloud SQL through the Auth Proxy sidecar, with a public IP

The instance has a public IP and no authorized networks, so nothing can connect except through the Cloud SQL Auth Proxy, which authenticates with IAM and encrypts the link. The proxy runs as a native sidecar of `orders`, `inventory` and `payments` and listens on `127.0.0.1:5432`.

- **Private IP** (VPC peering or Private Service Connect) removes the public endpoint, but adds a peering range, a service networking connection that is awkward to destroy, and a firewall story, for a cluster that lives an hour. It is on the roadmap.

### Workload Identity principals, no Google service account

Terraform grants `roles/cloudsql.client` directly to the Kubernetes principals `ns/shop/sa/{orders,inventory,payments}` of the workload pool (`principal://iam.googleapis.com/.../subject/ns/shop/sa/<svc>`).

- **A Google service account per service** needs an annotation on each Kubernetes ServiceAccount, `iam.workloadIdentityUser` bindings and three more resources. Direct principals need none of that, and the ServiceAccounts stay as they are on kind.

### A password user, not IAM database authentication

The database user is `saga`, with a password from `random_password` kept in Terraform state. The password is copied into a Kubernetes Secret by the bootstrap, as on kind.

- **IAM database authentication** needs a Cloud SQL IAM user, and a Kubernetes principal cannot be one: only user accounts and Google service accounts can. Using it would bring back the service accounts rejected above.

### The GKE Gateway, not Envoy Gateway

GKE provides the load balancer: the Gateway class `gke-l7-global-external-managed` creates it from the same `HTTPRoute` as on kind.

- **Envoy Gateway on GKE** would run a second controller and put a Service of type LoadBalancer behind it, to get what the managed class already gives.

### Overlays, not a second copy of the values

GCP differences live in `deploy/gcp/values/*.yaml`, added after `deploy/local/values/*.yaml` by the apps chart (`valuesOverlay`). The CI tag bump still edits only the local files, so one image tag deploys on both.

- **A second set of full values files** would drift from the first and need its own tag bump.

### Plan B: in-cluster Postgres

If Cloud SQL cannot be used (quota, org policy, time), the same cluster runs with the in-cluster Postgres of the local platform: no proxy, no overlay for the database, and the same Terraform applied with `-target=google_container_node_pool.pool`, so only the APIs, the network, the cluster and the node pool are created (the steps are in the day-5 tour, section 9). Cost and risk are lower, the managed-database part of the demo is lost.

## Alternatives considered

- Private IP, a Google service account per service, IAM database authentication, Envoy Gateway and duplicated values: each rejected above.
- **Autopilot.** It restricts Pod settings and hides the node pool; Standard with spot nodes is cheaper and closer to what kind showed.
- **Regional cluster and a high-availability instance.** Three zones of nodes and a standby cost several times more and prove nothing a one-off run needs.

## Consequences

- The Terraform state holds the database password, so the state bucket is private and the state is never committed. `.gitignore` covers `terraform.tfvars`, state and backend config.
- `db-f1-micro` allows 25 connections, so each service keeps a small pool (`pool_max_conns=4`).
- The cluster creates and removes the default node pool (`remove_default_node_pool = true`, `initial_node_count = 1`) because that works on any GKE version. Newer versions let the provider omit both, and it prints a deprecation warning on `validate`, which is accepted.
- The database user and databases use `deletion_policy = "ABANDON"`: dropping them can fail (the user owns objects, databases have live connections), and deleting the instance removes them anyway.
- The nodes use the default Compute Engine service account with the `cloud-platform` scope; a dedicated minimal node service account is for a later iteration.
- Spot nodes can be reclaimed at any time; acceptable for a run that is torn down.
- Instance and cluster have `deletion_protection = false` and the instance has no backups: `make gcp-down` must be able to remove everything, and the data is a demo.
- Terraform is checked offline in CI with the pinned image (`init -backend=false`, `fmt -check`, `validate`); `apply` is a manual step because it spends money.
- A deleted Cloud SQL instance's name stays reserved for about a week, so the instance is named `order-saga-<hex>` with a `random_id` suffix; a run soon after a teardown gets a new name, and the connection name is read from Terraform's output.
- Resources the Gateway controller creates (forwarding rules, backend services, NEGs) are not in Terraform state, so teardown deletes the Gateway first.
