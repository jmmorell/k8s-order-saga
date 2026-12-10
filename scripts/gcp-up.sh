#!/usr/bin/env bash
# Creates the GKE cluster and the Cloud SQL instance with Terraform (infra/gcp, ADR 0011), then
# installs NATS, Mailpit, the observability stack (with the deploy/gcp/values overlay), the GKE
# Gateway and Argo CD, and hands the workload to Argo CD's app-of-apps (deploy/gcp/root.yaml).
# Needs GCP_PROJECT and TF_STATE_BUCKET (an existing GCS bucket); ARGOCD_REVISION (default main) is
# the Git revision Argo CD tracks. Safe to re-run: Terraform converges, the Secrets are created only
# if absent and every chart is a helm upgrade. GCP_DRY_RUN=1 prints the commands instead.
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=../deploy/local/versions.env
source deploy/local/versions.env
# shellcheck source=lib/cluster.sh
source scripts/lib/cluster.sh
# shellcheck source=lib/gcp.sh
source scripts/lib/gcp.sh

SERVICES=(orders inventory payments notifications loadgen)
ARGOCD_REVISION=${ARGOCD_REVISION:-main}
VALUES_OVERLAY=gcp
INSTALL_METRICS_SERVER=false # GKE ships metrics-server
APPS_TIMEOUT=600             # first image pulls and the Cloud SQL proxy take longer than on kind

check_prereqs() {
  require_env GCP_PROJECT TF_STATE_BUCKET
  # It is substituted into deploy/gcp/root.yaml with sed.
  if ! [[ $ARGOCD_REVISION =~ ^[A-Za-z0-9._/-]+$ ]]; then
    echo "ARGOCD_REVISION '$ARGOCD_REVISION' is not a plain branch, tag or commit name" >&2
    exit 1
  fi
  require_tools gcloud terraform kubectl helm openssl
  require_adc
}

terraform_apply() {
  tf_init
  echo "==> terraform apply (project $GCP_PROJECT)"
  terraform -chdir="$TF_DIR" apply -input=false -auto-approve -var "project_id=$GCP_PROJECT"
}

# deploy/local/platform/namespaces.yaml minus envoy-gateway-system: GKE provides the Gateway, so
# Envoy Gateway is not installed. awk drops the YAML document that names that namespace.
apply_namespaces() {
  echo "==> applying namespaces (without envoy-gateway-system)"
  awk '
    function flush() { if (doc != "" && doc !~ /\n  name: envoy-gateway-system\n/) printf "%s---\n", doc; doc = "" }
    /^---$/ { flush(); next }
    { doc = doc $0 "\n" }
    END { flush() }
  ' deploy/local/platform/namespaces.yaml | "${K[@]}" apply -f -
}

# Secret postgres (key password) in shop, from Terraform's generated password, only if absent. The
# password goes from terraform to kubectl through a pipe: never printed, never in a command line.
ensure_postgres_secret() {
  echo "==> ensuring postgres secret"
  if ! dry && "${K[@]}" -n shop get secret postgres >/dev/null 2>&1; then
    return
  fi
  terraform -chdir="$TF_DIR" output -raw db_password |
    "${K[@]}" -n shop create secret generic postgres --from-file=password=/dev/stdin >/dev/null
}

wait_platform() {
  echo "==> waiting for platform pods"
  "${K[@]}" -n platform rollout status statefulset/nats --timeout=300s
  "${K[@]}" -n platform rollout status deployment/mailpit --timeout=180s
}

# The GKE Gateway shop (gke-l7-global-external-managed), its health check on /healthz, and the
# same HTTPRoute as on kind. The load balancer is created asynchronously; wait_gateway waits for it.
apply_gateway() {
  echo "==> applying the gateway"
  "${K[@]}" apply -f deploy/gcp/gateway/gateway.yaml -f deploy/gcp/gateway/healthcheckpolicy.yaml \
    -f deploy/local/gateway/httproute.yaml
}

# The root Application with REVISION (its targetRevision and the revision parameter) and
# CLOUDSQL_INSTANCE replaced. Only the targetRevision:/value: lines are rewritten, so the
# placeholders in the header comment stay; the check afterwards fails if one is left unfilled.
apply_root_app() {
  local conn manifest
  conn=$(terraform -chdir="$TF_DIR" output -raw instance_connection_name)
  if dry; then conn='<instance_connection_name>'; fi
  echo "==> applying the root Application (revision $ARGOCD_REVISION, instance $conn)"
  manifest=$(sed -E \
    -e "s#^( *(targetRevision|value): )REVISION\$#\1${ARGOCD_REVISION}#" \
    -e "s#^( *value: )CLOUDSQL_INSTANCE\$#\1${conn}#" deploy/gcp/root.yaml)
  if grep -v '^ *#' <<<"$manifest" | grep -qE 'REVISION|CLOUDSQL_INSTANCE'; then
    echo "deploy/gcp/root.yaml: a placeholder was not replaced" >&2
    exit 1
  fi
  "${K[@]}" apply -f - <<<"$manifest"
}

wait_gateway() {
  echo "==> waiting for the gateway address (the load balancer takes a few minutes)"
  "${K[@]}" -n shop wait --for=condition=Programmed gateway/shop --timeout=900s
  local deadline=$((SECONDS + 300)) ip
  while ip=$(gateway_ip); [ -z "$ip" ]; do
    [ "$SECONDS" -lt "$deadline" ] || { echo "gateway shop has no address" >&2; exit 1; }
    sleep 10
  done
}

check_prereqs
terraform_apply
get_credentials
apply_namespaces
ensure_postgres_secret
ensure_grafana_secret
install_nats
install_mailpit
wait_platform
install_observability
apply_gateway
install_argocd
apply_root_app
if dry; then
  echo "==> dry run: skipping wait_apps and wait_gateway"
  ip='<gateway-ip>'
else
  wait_apps
  wait_gateway
  ip=$(gateway_ip)
fi
echo "==> GKE cluster ready (context $CTX, Argo CD tracking $ARGOCD_REVISION)"
echo "orders: http://$ip/orders"
echo "next:   make gcp-smoke | make gcp-policy-test | make gcp-evidence | make gcp-down"
