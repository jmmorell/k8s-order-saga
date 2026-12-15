# Day 5 tour: the same saga on GKE, created and destroyed with Terraform

Day 4 ended with a locked-down saga on kind, deployed from Git. Day 5 runs the same thing once on Google Cloud: a GKE cluster on spot nodes, a managed Cloud SQL Postgres, and a public load balancer in front of `orders`. Terraform creates the infrastructure, `make gcp-up` installs the platform on top of it, Argo CD deploys the workload from Git exactly as on kind, and an hour later `make gcp-down` destroys all of it and proves that nothing billable is left. You did not write this code. This tour is how you come to own it: you do the prerequisites by hand, run the stack, look at each cloud-specific piece, and know what to check when it does not work.

**This costs real money**, a few euros at most if you follow the tour and tear down the same day (section 2 has the numbers). Never leave the cluster running overnight. The budget alert in section 0 is your safety net; `make gcp-down` is the real protection.

All the commands are written for zsh and bash and run from the repository root. Three environment variables drive everything; export them once per terminal:

```bash
export GCP_PROJECT=<project-id>      # the project from section 0; never committed anywhere
export TF_STATE_BUCKET=<bucket>      # the GCS bucket from section 0
export ARGOCD_REVISION=day5/gke-terraform   # the Git branch Argo CD follows (default: main)
```

`ARGOCD_REVISION` matters until the day-5 pull request is merged: the new files (`deploy/gcp/`, the chart's proxy support) exist only on this branch, so Argo CD must track it. After the merge, leave the variable out and it follows `main`. The branch must be pushed to GitHub, because Argo CD pulls from there.

Some commands run forever (port-forwards). Run those in a **second terminal** and stop them with Ctrl-C.

## A few words first

- **Terraform** describes infrastructure in files (`infra/gcp/*.tf`); `terraform apply` makes the real world match them and writes down what it created in a **state** file. Without that file Terraform could not tell what it owns, so the state is precious (and here it also contains the database password).
- **Remote state** means the state file lives in shared storage instead of on your laptop. Here it is a **GCS** (Google Cloud Storage) bucket, with **versioning** on so that every older copy is kept and a corrupted state can be rolled back.
- **GKE** is Google's managed Kubernetes. In **Standard** mode you choose the nodes. **Zonal** means one control plane in one zone (`europe-west1-b`), which is cheaper than a regional cluster (three zones). **Spot** nodes are VMs Google sells at a steep discount and may take back at any moment; fine for a run that lives an hour.
- **Cloud SQL** is managed Postgres: Google runs the server, patches it and stores the data; you get an address and credentials.
- **Workload Identity** lets a pod act as a Google identity without a key file. GKE runs a metadata server on each node; a pod that asks it for credentials gets a short-lived token for its Kubernetes ServiceAccount, and IAM can grant roles to that ServiceAccount directly (a "principal"). No JSON key to leak.
- **Cloud SQL Auth Proxy** is a small program that opens an encrypted connection to a Cloud SQL instance, authorised through IAM. The app connects to `127.0.0.1:5432` as if Postgres were local; the proxy does the rest. It runs as a **native sidecar**: an entry in `initContainers` with `restartPolicy: Always`. It starts before the app, keeps running next to it, and is stopped after it, which an ordinary second container does not guarantee.
- **GKE Gateway** is Google's implementation of the Gateway API (day 2): you write a `Gateway` and an `HTTPRoute`, and GKE builds a Google Cloud load balancer from them. Its backends are **NEGs** (network endpoint groups): the load balancer sends traffic straight to pod IPs instead of going through a node port.

## 0. Prerequisites you do by hand

Nothing here is automated, on purpose: it is account setup, and some of it costs money or needs your credentials.

**Install the tools** (macOS with Homebrew; `kubectl`, `helm` and `openssl` you already have):

```bash
brew install --cask gcloud-cli
gcloud components install gke-gcloud-auth-plugin
echo 'export PATH="$(brew --prefix)/share/google-cloud-sdk/bin:$PATH"' >> ~/.zshrc
source ~/.zshrc
brew install hashicorp/tap/terraform
gcloud --version; gke-gcloud-auth-plugin --version; terraform version
```

`kubectl` cannot talk to a GKE cluster without `gke-gcloud-auth-plugin` (the kubeconfig entry that `get-credentials` writes calls it for a token), and the Homebrew cask does not install it. The cask links only `gcloud`, `bq` and `gsutil` into Homebrew's `bin`; the plugin lands in the SDK's own `bin` folder, which is why the `PATH` line is needed. Every `gcp-*` script checks for it.

`terraform version` must show 1.17 or a newer 1.x: the module requires `~> 1.17`. (The offline check `make tf-check` runs the exact version pinned in `TERRAFORM_IMAGE`.)

The scripts run `terraform` from your PATH. The pinned Terraform image in `deploy/local/versions.env` is only for the offline check `make tf-check`, which also runs in CI.

**Create a dedicated project and link billing.** Use a project that holds nothing else. The leftover check in section 8 lists every compute and Cloud SQL resource in the project, so anything unrelated in it would make `make gcp-down` fail.

```bash
gcloud auth login
gcloud projects create <project-id>
gcloud billing accounts list
gcloud billing projects link <project-id> --billing-account=<billing-account-id>
```

Project IDs are global, so pick something unlikely to be taken. **Never commit it**: it goes only in `GCP_PROJECT`.

**Create a budget alert** at 20 EUR with thresholds at 50, 90 and 100 %. In the console: Billing, Budgets & alerts, Create budget, scope it to this project, amount 20 EUR, and add the three threshold rules (the default email goes to the billing admins). A budget alert only emails you, it does not stop spending; it is there so that a forgotten cluster does not go unnoticed for a month.

**Create the state bucket with versioning.** Bucket names are global too:

```bash
gcloud storage buckets create gs://<bucket> --project=<project-id> --location=europe-west1 --uniform-bucket-level-access --public-access-prevention
gcloud storage buckets update gs://<bucket> --versioning
gcloud storage buckets describe gs://<bucket> --format='value(versioning_enabled)'
```

You should see `True`. The bucket is private, and it must stay that way: the state holds the database password. It is the only thing that survives `make gcp-down` (a few kilobytes, effectively free), and Terraform finds it through `TF_STATE_BUCKET`. (The first command may ask to enable the Cloud Storage API for the project; accept.)

**Log in twice** (the first login you already did above). The two are different credentials: `gcloud auth login` is for the `gcloud` command, `gcloud auth application-default login` is for Terraform (it reads "application-default credentials"). `gcp-up` checks for the second and says so if it is missing.

```bash
gcloud auth application-default login
gcloud auth application-default set-quota-project <project-id>
```

**A note on kube contexts.** `gcloud container clusters get-credentials`, which `make gcp-up` runs, adds a context `gke_<project-id>_europe-west1-b_order-saga` to your kubeconfig and **switches your current context to it**. The scripts always pass `--context` explicitly, so they do not care, but a plain `kubectl get pods` typed afterwards talks to GKE. To go back to kind:

```bash
kubectl config use-context kind-order-saga
```

In this tour every command passes the context explicitly, through a variable:

```bash
export CTX=gke_${GCP_PROJECT}_europe-west1-b_order-saga
```

## 1. Check the module offline first

Before spending anything, check what you can without a GCP account:

```bash
make tf-check
```

You should see `TF OK`, with one warning in the output about `remove_default_node_pool` being deprecated. The warning is expected and deliberate (ADR 0011): GKE always creates a default node pool, and this form (create it, remove it at once) works on every GKE version, while the newer form of the provider depends on a recent one. A harmless warning is better than a one-shot paid run that fails halfway.

`make tf-check` runs `terraform init -backend=false`, `fmt -check` and `validate` in the pinned container: syntax and types, no state and no API calls.

You can also see what `gcp-up` would do without doing it. `GCP_DRY_RUN=1` replaces `terraform`, `gcloud`, `kubectl` and `helm` with functions that print the command (`+ ...`) and do nothing:

```bash
GCP_DRY_RUN=1 make gcp-up
```

You should see the steps in order: `terraform init`, `terraform apply`, `get-credentials`, the namespaces, the Secrets, the Helm installs, the gateway, Argo CD, the root Application. The same flag works for `gcp-down`, `gcp-smoke` and `gcp-evidence`.

## 2. What it costs

Prices are **approximate**, for `europe-west1`, and they change: check the [Compute Engine](https://cloud.google.com/compute/vm-instance-pricing), [Cloud SQL](https://cloud.google.com/sql/pricing), [GKE](https://cloud.google.com/kubernetes-engine/pricing) and [load balancing](https://cloud.google.com/vpc/network-pricing) pages before you rely on them.

| Resource | In this module | Approximate per hour |
|---|---|---|
| 3 spot `e2-standard-2` nodes | `google_container_node_pool.pool` | about 0.05 to 0.10 EUR for all three (spot prices move) |
| 3 boot disks, 30 GB `pd-balanced` | same pool | well under 0.01 EUR |
| Cloud SQL `db-f1-micro`, 10 GB SSD, no HA, no backups | `google_sql_database_instance.this` | about 0.02 EUR |
| Load balancer forwarding rule | created by the Gateway, not by Terraform | about 0.02 EUR |
| GKE zonal cluster management fee | `google_container_cluster.this` | 0.10 USD, **covered by the free tier credit** (one zonal cluster per billing account) |
| NATS PVC, Cloud NAT, logging | NATS disk 1 GB; no NAT; logs limited to system components | negligible |

A realistic total is **0.10 to 0.20 EUR per hour**, so a four-hour session is around one euro. The 20 EUR budget is far above that: it only fires if something stays on for days. The free tier credit is applied to the cluster fee of the first zonal (or Autopilot) cluster of the billing account; a second cluster in the same account would pay the fee.

## 3. `make gcp-up`

```bash
make gcp-up
```

It takes about 15 to 25 minutes, most of it Google creating the cluster and the database. It is safe to re-run (section 3.1). The script is `scripts/gcp-up.sh`; the shared install functions are in `scripts/lib/cluster.sh` (the same ones `local-up.sh` uses, with the kube context and a values overlay as parameters) and `scripts/lib/gcp.sh`. Phases, in order:

1. **Prerequisites.** `gcloud`, `gke-gcloud-auth-plugin`, `terraform`, `kubectl`, `helm`, `openssl`, `git`, application-default credentials, and the two variables. It stops at the first one that is missing and names it. It also fetches `ARGOCD_REVISION` from `origin` and fails if that revision lacks `deploy/gcp` or is not pushed (Argo CD pulls from GitHub, not from your checkout); if it is your checked-out branch and your local commits differ from GitHub's, it warns.
2. **`terraform init` and `apply`.** Creates the APIs, the VPC, the cluster, the node pool, the Cloud SQL instance, the three databases, the user and the IAM bindings. Section 4 reads the plan.
3. **`gcloud container clusters get-credentials`.** Adds and selects the GKE context (see section 0).
4. **Namespaces.** `deploy/local/platform/namespaces.yaml` minus `envoy-gateway-system`: GKE provides the load balancer, so Envoy Gateway is not installed. The Pod Security labels are the same as on kind.
5. **Secrets.** `postgres` in `shop`, holding the password Terraform generated (created only if absent, so a second run never changes it), and `grafana-admin`.
6. **NATS, Mailpit and the observability stack.** NATS and the stack through Helm with the same values as on kind plus `deploy/gcp/values/kube-prometheus-stack.yaml` on top. There is no Postgres (Cloud SQL replaces it) and no metrics-server (GKE ships one).
7. **The Gateway.** `deploy/gcp/gateway/gateway.yaml`, its health check and `deploy/local/gateway/httproute.yaml` unchanged.
8. **Argo CD** and **the root Application**, `deploy/gcp/root.yaml`, with the branch and the Cloud SQL instance connection name filled in (neither is stored in Git). From here Argo CD deploys the five services, the dashboard and rules, and the NetworkPolicies.
9. **Waiting.** For the eight Applications to be `Synced` and `Healthy`, then for the Gateway to be `Programmed` and have an address (the load balancer takes a few minutes).

It ends with `orders: http://<ip>/orders`. Look at what it made:

```bash
kubectl --context $CTX get nodes -o wide
kubectl --context $CTX get applications -n argocd
kubectl --context $CTX get gateway,httproute,healthcheckpolicy -n shop
```

You should see three nodes (their names start with `gke-order-saga-pool`), eight Applications `Synced` and `Healthy`, and the Gateway `shop` with an `ADDRESS` and `PROGRAMMED: True`.

### 3.1 Run it twice

Idempotency is a requirement, not a nicety: if `gcp-up` fails halfway (a quota, a timeout) you fix the cause and run it again.

```bash
make gcp-up
```

You should see Terraform report `No changes. Your infrastructure matches the configuration.` and the Helm steps print `Release "..." has been upgraded`. The `postgres` Secret is not touched, so the password in Cloud SQL and in the cluster still match. Check that the services stayed up:

```bash
kubectl --context $CTX get pods -n shop
```

You should see the same pods, with no new restarts.

## 4. Reading the Terraform plan

You have already applied. To read what Terraform manages, without changing anything:

```bash
terraform -chdir=infra/gcp state list
terraform -chdir=infra/gcp plan -var project_id=$GCP_PROJECT
```

The state list shows 19 entries (18 resources plus the `data.google_project` lookup); the plan says `No changes`. (If `terraform` complains that it is not initialised, run `make gcp-up` once first, or `terraform -chdir=infra/gcp init -backend-config=bucket=$TF_STATE_BUCKET`.) The files:

- **`main.tf`**: four `google_project_service` (enabling the `container`, `sqladmin`, `compute` and `cloudresourcemanager` APIs, the last for the project-number lookup and the IAM bindings; `disable_on_destroy = false` so destroy does not switch off APIs other things might use), the VPC and subnet (`10.10.0.0/20`, plus secondary ranges for pods `10.20.0.0/16` and services `10.30.0.0/20`, as GKE's VPC-native networking requires), the cluster and the node pool.
- **`cloudsql.tf`**: the Cloud SQL instance, named `order-saga-<4 hex digits>` from a `random_id` because a deleted instance's name stays reserved for about a week (`POSTGRES_17`, `db-f1-micro`, zonal, 10 GB, no backups, public IP with **no authorized networks**: nothing can connect except through the proxy), the databases `orders`, `inventory` and `payments`, the user `saga` with a password from `random_password`, and three `google_project_iam_member`.
- **`outputs.tf`**: the values the bootstrap reads, one of them marked `sensitive` (the password; it is not printed in a plan or an apply).
- **`versions.tf`**: exact provider versions, the `gcs` backend (the bucket comes from `-backend-config`, never from a committed file), and `.terraform.lock.hcl` pinning the provider checksums.

Points to look at in the plan:

- **The cluster.** `ADVANCED_DATAPATH` is **Dataplane V2** (Cilium instead of kindnet), the part that enforces the NetworkPolicies. `workload_pool` is `<project>.svc.id.goog`, which turns Workload Identity on. `gateway_api_config` with `CHANNEL_STANDARD` installs the Gateway API CRDs and controller. `deletion_protection = false` is what lets `terraform destroy` delete it. `logging_config` and `monitoring_config` are limited to `SYSTEM_COMPONENTS`: our workloads send telemetry to our own stack (ADR 0008), not to Google's.
- **The node pool.** `spot = true`, three `e2-standard-2`, `workload_metadata_config { mode = "GKE_METADATA" }` (the setting that makes the Workload Identity metadata server answer on the nodes).
- **The IAM bindings.** Read the `member` string of `google_project_iam_member.cloudsql_client["orders"]` in the plan or the state: `principal://iam.googleapis.com/projects/<number>/locations/global/workloadIdentityPools/<project>.svc.id.goog/subject/ns/shop/sa/orders`. That is a Kubernetes ServiceAccount (`orders` in `shop`) named as an IAM principal, granted `roles/cloudsql.client`. There is no Google service account anywhere; section 5 shows it working.
- **`random_password.db`** appears in the state, so the state is a secret. This is why the bucket is private and why `.gitignore` covers `*.tfstate`.

The trade-offs (public IP versus private IP, principals versus service accounts, Gateway versus Envoy) are in [ADR 0011](adr/0011-gcp-gke-cloud-sql.md).

## 5. Workload Identity and the proxy logs

A service on GCP has two containers: the proxy (`cloud-sql-proxy`, the native sidecar) and the service itself. Look at the pod:

```bash
kubectl --context $CTX get pod -n shop -l app.kubernetes.io/name=orders -o jsonpath='{range .items[0].spec.initContainers[*]}{.name}{" restartPolicy="}{.restartPolicy}{" args="}{.args}{"\n"}{end}'
```

You should see `cloud-sql-proxy restartPolicy=Always args=["--port=5432","--address=127.0.0.1","<project>:europe-west1:order-saga-<hex>"]`, where `<hex>` is the instance's random suffix (`terraform -chdir=infra/gcp output instance_connection_name`). (The project ID appears here, since it is real output; do not paste it into the repository.) The chart builds this from `cloudSqlProxy` in `charts/service/templates/deployment.yaml`; Argo CD sets the instance as a helm parameter from the root Application, and `deploy/gcp/values/orders.yaml` switches it on and sets `DATABASE_URL` to `127.0.0.1:5432`. The proxy has the same `restricted` securityContext as the services.

Now the logs:

```bash
kubectl --context $CTX -n shop logs deploy/orders -c cloud-sql-proxy
```

You should see a line that says the proxy is `ready for new connections` on `127.0.0.1:5432`, then, depending on the proxy version, a line for each connection `orders` opens from its pool. If that line is missing, the next section's troubleshooting applies.

**Why it works with no token mounted.** Day 4 turned `automountServiceAccountToken` off, so there is no token file in the pod, and you might expect the proxy to be unable to authenticate. It does not need the token file: it asks the GKE metadata server (on the node, at `169.254.169.252:988`), which identifies the pod by its network address and answers with a short-lived Google access token for the pod's identity, the principal Terraform granted `cloudsql.client`. Nothing for the pod to steal from its own filesystem. Two NetworkPolicies make this possible, and you can read them:

```bash
kubectl --context $CTX get networkpolicy egress-cloudsql -n shop -o yaml
```

You should see the pods `orders`, `inventory` and `payments` allowed out to TCP 3307 (the Cloud SQL server) and 443 (the Cloud SQL Admin API, which the proxy calls) on public addresses, to `169.254.169.252` on 988 and to `169.254.169.254` on 80 (the two metadata addresses). It replaces `egress-postgres`, and it is defined in `deploy/gcp/policies/egress-cloudsql.yaml`; the kustomization next to it reuses every file of `deploy/local/policies` and patches two things (it is a kustomization, because the policies are shared with kind and not copied).

**Prove the identity is what matters.** The database only accepts connections that pass IAM. You can see which principal got access in the project's IAM policy:

```bash
gcloud projects get-iam-policy $GCP_PROJECT --flatten='bindings[].members' --filter='bindings.role:roles/cloudsql.client' --format='value(bindings.members)'
```

You should see three `principal://...subject/ns/shop/sa/{orders,inventory,payments}` lines (with your project number and ID in them).

## 6. Smoke test, policy test and Grafana

```bash
make gcp-smoke
```

You should see `SMOKE OK`. It differs from `make local-smoke` in one respect: a Gateway that is `Programmed` can still answer 404 or 502 for several minutes (the load balancer propagates, health checks must pass), so the script first waits, up to 10 minutes, until `orders` answers 2xx through the public IP. **That readiness wait places one ordinary order** (the only 2xx route that needs nothing to exist first), so one extra order shows up in the database and the metrics. Then it runs the same `scripts/smoke.sh` as kind, against `http://<ip>`.

```bash
make gcp-policy-test
```

You should see `POLICY OK`. It is `scripts/policy-test.sh` with `TARGET=gcp`: the same Pod Security checks and traffic probes as on kind, minus the Envoy namespace and the Postgres probes, plus one: a `shop` pod that is not one of the three database services must **not** reach the metadata server `169.254.169.252:988`. That proves Dataplane V2 enforces the policies, which day 4 could only promise ("on GKE the policies must be re-verified").

Now look at the saga in Grafana. The `make grafana` target is hard-wired to kind, so use the GKE context in a second terminal:

```bash
kubectl --context $CTX -n observability port-forward svc/kps-grafana 3000:80
```

```bash
kubectl --context $CTX -n observability get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 --decode; echo
```

Open `http://localhost:3000`, user `admin`. Open the **Order saga** dashboard (give loadgen a few minutes of traffic) and Explore, Tempo, `{ span.order.id = "<order id>" }` for one order from `make order` (set `ORDERS_URL=http://<ip>` first). Take two screenshots: one trace and the dashboard. Save them in `docs/evidence/gcp/` (for example `trace.png` and `dashboard.png`), and check that neither shows the project ID (the node names and the Grafana header do not, but a browser tab or a cluster name in a panel might).

## 7. `make gcp-evidence`

```bash
make gcp-evidence
```

You should see one `==> docs/evidence/gcp/<name>.txt` line per file and `EVIDENCE OK`. The files: `nodes`, `pods`, `applications`, `gateway`, `proxy-log` (the last 20 lines of each proxy), `smoke` (which runs `gcp-smoke` again, so it places another order) and `terraform-state`. Every file has the project ID replaced by `<project>`, and the script fails if one still contains it or the database password. Read each file before committing: the script's check is a safety net, not a review. The evidence is committed together with your screenshots, and only then is the pull request opened.

## 8. `make gcp-down` and `GCP CLEAN`

```bash
make gcp-down
```

It takes about 10 to 15 minutes. The order matters, and the reason is the second thing that goes wrong in this day:

1. **Delete the Gateway and the PVCs first.** The GKE Gateway controller, not Terraform, created the forwarding rules, backend services and NEGs. Terraform does not know them, and the NEGs sit in the VPC, so `terraform destroy` would fail on the network (or worse, leave the load balancer behind, which keeps billing). The script deletes the HTTPRoute, the health check policy and the Gateway, uninstalls NATS and deletes the PVCs (NATS's persistent disk is a Compute Engine disk that outlives the cluster otherwise).
2. **Wait until they are gone.** It polls `gcloud compute forwarding-rules`, `network-endpoint-groups` and `disks` until nothing of ours is listed, up to 10 minutes.
3. **`terraform destroy`.** Cluster, node pool, Cloud SQL, network, IAM bindings.
4. **The leftover check.** It lists GKE clusters, instances, Cloud SQL instances, forwarding rules, addresses, disks and NEGs in the **whole project**, plus firewall rules in the `order-saga` network, and fails if any is left. That is why you use a dedicated project: a VM you made there for another purpose would be reported as a leftover.

You should see `GCP CLEAN` at the end. If you see `GCP NOT CLEAN, still in project ...` followed by a list, **do not walk away**: delete those resources (console or `gcloud ... delete`) and run `make gcp-down` again. It is safe to re-run after a partial destroy; without a cluster it skips the Kubernetes part, but stops if the Gateway's load balancer or NEGs are still there (section 10.1). If `terraform destroy` fails, the leftover check still runs and the script fails.

Then confirm in the console (Billing, Reports, filtered by this project) that nothing is running, and switch back to kind:

```bash
kubectl config use-context kind-order-saga
```

The state bucket stays, and the enabled APIs stay (they cost nothing). To remove the whole thing, delete the project (`gcloud projects delete <project-id>`); that is also the cleanest guarantee of a zero bill.

## 9. Plan B: Postgres inside the cluster

ADR 0011 keeps a fallback. If Cloud SQL costs you more than about half a day (an organisation policy that blocks public IPs, a quota, an IAM permission you cannot get), run the same GKE cluster with the in-cluster Postgres from day 2. You lose the managed-database half of the demo and keep the rest: Terraform, GKE, the Gateway, the policies. **No code exists for this; the steps are manual.**

1. **Create only the cluster.** From `infra/gcp`, apply just the network and the cluster, so Cloud SQL and its IAM bindings are not created:
   ```bash
   terraform -chdir=infra/gcp init -backend-config=bucket=$TF_STATE_BUCKET
   terraform -chdir=infra/gcp apply -var project_id=$GCP_PROJECT -target=google_container_node_pool.pool
   ```
   `-target` also creates what the pool depends on (APIs, VPC, subnet, cluster). Terraform warns that targeted applies are for exceptional cases; this is one.
2. **Credentials, then the platform the way `gcp-up.sh` does, except Postgres.** `gcloud container clusters get-credentials order-saga --zone europe-west1-b --project $GCP_PROJECT`; apply the namespaces without `envoy-gateway-system`; create the `grafana-admin` Secret; install NATS, Mailpit, the observability stack (with `-f deploy/gcp/values/kube-prometheus-stack.yaml`) and Argo CD. The functions in `scripts/lib/cluster.sh` are the commands; read them and run the same `helm upgrade --install` lines by hand.
3. **Postgres.** `kubectl --context $CTX apply -f deploy/local/platform/postgres.yaml`, with a `postgres` Secret (key `password`, from `openssl rand -hex 16`) in **both** `platform` and `shop`, as `scripts/local-up.sh` creates them.
4. **The root Application without the overlay.** Apply `deploy/argocd/root.yaml` with the revision filled in (as `local-up.sh` does), not `deploy/gcp/root.yaml`: the services then use `deploy/local/values` only, with no proxy and `DATABASE_URL` pointing at `postgres.platform`. The policies are then the local ones, which keep `egress-postgres` but have no allow for the load balancer: add the two ranges `35.191.0.0/16` and `130.211.0.0/22` on TCP 8080 to `orders-ingress` by hand (the patch file `deploy/gcp/policies/patches/orders-ingress-lb.yaml` shows what to add).
5. **The Gateway.** `kubectl apply -f deploy/gcp/gateway/gateway.yaml -f deploy/gcp/gateway/healthcheckpolicy.yaml -f deploy/local/gateway/httproute.yaml`.
6. **Smoke test and teardown.** `make gcp-smoke` works unchanged. `make gcp-policy-test` fails its Cloud SQL-specific probes, which is expected. For the teardown, `make gcp-down` still works: it deletes the Gateway and PVCs (Postgres's PVC included), runs `terraform destroy` (which only knows about what was created) and does the leftover check.

## 10. When it does not work

The five things most likely to go wrong, in the order you will meet them.

**1. `make gcp-down` ends with `GCP NOT CLEAN`, or `terraform destroy` fails on the network.** Something the Gateway controller created is still there. See what, in the project:

```bash
gcloud compute forwarding-rules list --project $GCP_PROJECT
gcloud compute network-endpoint-groups list --project $GCP_PROJECT
gcloud compute disks list --project $GCP_PROJECT
```

Forwarding rules named `gkegw...` and NEGs in the `order-saga` network belong to the Gateway; disks named `pvc-...` to a PersistentVolumeClaim. Firewall rules in the `order-saga` network (`gcloud compute firewall-rules list --project $GCP_PROJECT --filter='network~/networks/order-saga$'`) can also keep the network from being deleted; the leftover check lists them. If the cluster still exists, check that the Gateway is gone (`kubectl --context $CTX get gateway -A`). If the cluster is already destroyed, nothing will delete the Gateway's resources any more, and `make gcp-down` stops before `terraform destroy` with the list and the commands. Delete them by hand in this order, each with `--project $GCP_PROJECT` (list the `gkegw` ones of each kind with `gcloud compute <kind> list --filter='name~^gkegw'`): `forwarding-rules`, `target-http-proxies`, `url-maps`, `backend-services`, `health-checks` (all `delete <name> --global`), then `network-endpoint-groups delete <name> --zone europe-west1-b`, then `disks delete <pvc-...> --zone europe-west1-b`, and any firewall rule left in the network (`firewall-rules delete <name>`). Wait a minute and run `make gcp-down` again, which finishes the destroy and re-checks.

**2. A service never becomes Ready (`CrashLoopBackOff`, or `0/2` or `1/2`).** Start with the proxy:

```bash
kubectl --context $CTX -n shop logs deploy/orders -c cloud-sql-proxy
kubectl --context $CTX -n shop describe pod -l app.kubernetes.io/name=orders
```

- `ready for new connections` is missing and the log says it could not get credentials or an access token: the proxy cannot reach the metadata server. Run `make gcp-policy-test`; check that `egress-cloudsql` exists in `shop` and allows `169.254.169.252` on TCP 988 and `169.254.169.254` on 80.
- `permission denied`, `cloudsql.instances.get` or `Cloud SQL Admin API has not been used`: the IAM binding or the API is missing. Re-run `make gcp-up` (Terraform converges) and compare the principal in the project's IAM policy (section 5) with the pod's namespace and ServiceAccount.
- `password authentication failed` in the **service's** log (not the proxy's): the `postgres` Secret does not match the Cloud SQL user. This happens if the Secret was created from an older Terraform state; delete it and run `make gcp-up` (it is recreated from the current state): `kubectl --context $CTX -n shop delete secret postgres`, then restart the pods.
- The service logs failed connection attempts at start-up for a few seconds and then settles: it started before the proxy was listening, and the database connection retries every second until it answers. The proxy has no startup probe yet (it is in the backlog). A restart here points to something else, such as a crash; read the service's previous log (`--previous`).

**3. The Gateway is `Programmed` but the address returns 502 or 404.** Often it is only the load balancer still propagating (a few minutes); `make gcp-smoke` waits for this. If it persists beyond ten minutes, the load balancer thinks `orders` is unhealthy. GKE's default health check requests `/`, which `orders` answers with 404, so we override it:

```bash
kubectl --context $CTX -n shop get healthcheckpolicy orders -o yaml
kubectl --context $CTX -n shop describe gateway shop
gcloud compute backend-services list --project $GCP_PROJECT
gcloud compute backend-services get-health <backend-service-name> --global --project $GCP_PROJECT
```

The policy must target the Service `orders` with `requestPath: /healthz` on port 8080. `get-health` shows each pod IP as `HEALTHY` or `UNHEALTHY`. If every endpoint is unhealthy while the policy is right, Google's health-check probes are being blocked: `orders-ingress` must admit `35.191.0.0/16` and `130.211.0.0/22` on TCP 8080 (`kubectl --context $CTX get networkpolicy orders-ingress -n shop -o yaml`). If it still fails, the global managed load balancer may probe from ranges beyond those two; the proxy-only subnet is not involved for a global external load balancer, but check Google's documented health-check ranges and add what is missing in `deploy/gcp/policies/patches/orders-ingress-lb.yaml`.

**4. A mail from Alertmanager about the scheduler, controller manager, etcd or kube-proxy.** GKE's control plane runs outside the cluster, so kube-prometheus-stack cannot scrape those components and its default rules fire or stay empty. `deploy/gcp/values/kube-prometheus-stack.yaml` switches those scrapes and rules off. If you still get such a mail, the overlay was not applied: check that `helm get values kps -n observability --kube-context $CTX` lists `kubeScheduler: {enabled: false}`, and re-run `make gcp-up` (it passes the overlay as a second `-f`). The mail goes to Mailpit; read it through a port-forward of `svc/mailpit` in `platform`, port 8025.

**5. `make gcp-up` fails halfway.** Read the last `==>` line to see the phase, fix the cause (a quota in Terraform's error, `gcloud` not logged in, a pod not Ready) and run `make gcp-up` again: Terraform continues from the state, the Secrets are created only if absent, the Helm installs are upgrades. Two special cases: if `terraform apply` ends with `Error acquiring the state lock`, a previous run was interrupted; `terraform -chdir=infra/gcp force-unlock <id>` clears it once you are sure nothing is running. If `terraform output` fails because the state is empty or the bucket is wrong, the `postgres` Secret must not be created from it (check `echo $TF_STATE_BUCKET`).

**Also:** names do not resolve (`lookup nats.platform... i/o timeout` in a service log): the DNS NetworkPolicies allow port 53 only to pods labelled `k8s-app: kube-dns` in `kube-system`. Check that GKE's DNS pods carry that label (`kubectl --context $CTX -n kube-system get pods -l k8s-app=kube-dns`); if the cluster uses another DNS provider (Cloud DNS for GKE, or NodeLocal DNSCache on `169.254.20.10`), the egress rules need that destination instead. `make gcp-*` says `GCP_PROJECT is not set` (export it, section 0); `kubectl` talks to the wrong cluster (`kubectl config use-context kind-order-saga`, or pass `--context $CTX`); the spot nodes were reclaimed (`kubectl get nodes` shows fewer than three; GKE replaces them within minutes and the pods reschedule).

## Before you leave

After `make gcp-down` printed `GCP CLEAN`:

```bash
gcloud compute instances list --project $GCP_PROJECT; gcloud sql instances list --project $GCP_PROJECT; gcloud container clusters list --project $GCP_PROJECT
kubectl config current-context
```

You should see `Listed 0 items.` for the three lists (or no output) and `kind-order-saga`. Then the evidence: `ls docs/evidence/gcp` shows the `.txt` files and your two screenshots, and `git grep -n "$GCP_PROJECT"` finds nothing in the repository.

## Going further

[ADR 0011](adr/0011-gcp-gke-cloud-sql.md) records each decision with the alternative it rejected: the proxy sidecar and public IP versus private IP, Workload Identity principals versus Google service accounts, a password user versus IAM database authentication, the GKE Gateway versus Envoy Gateway, overlays versus copied values, and Plan B. The deferred smaller findings are in [docs/backlog.md](backlog.md) under "Day 5". When you have finished this tour and the [Day 5 checkpoint](checkpoints.md#day-5-checkpoint), you should be able to defend the ADR.
