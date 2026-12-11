# shellcheck shell=bash
# Settings and helpers shared by the scripts/gcp-*.sh scripts (ADR 0011). Sourced after cd to the
# repo root. GCP_PROJECT is required (it is never committed); TF_STATE_BUCKET only where a script
# calls require_env with it.
#
# GCP_DRY_RUN=1 replaces terraform, gcloud, kubectl and helm with functions that print the command
# on stderr ("+ ...") and succeed with no output, so the order of the steps can be read without
# the tools, credentials or a project. Loops that wait on live state are skipped in a dry run.

GCP_ZONE=europe-west1-b
CLUSTER=order-saga
TF_DIR=infra/gcp
GCP_DRY_RUN=${GCP_DRY_RUN:-0}

dry() { [ "$GCP_DRY_RUN" = 1 ]; }

# Fails unless every named environment variable is set. GCP_PROJECT goes into commands and into
# the evidence redaction pattern, so it must be a plain project ID.
require_env() {
  local v
  for v in "$@"; do
    [ -n "${!v:-}" ] || { echo "$v is not set" >&2; exit 1; }
  done
  if ! [[ ${GCP_PROJECT:-} =~ ^[a-z][a-z0-9-]*$ ]]; then
    echo "GCP_PROJECT '${GCP_PROJECT:-}' is not a plain project ID" >&2
    exit 1
  fi
  CTX="gke_${GCP_PROJECT}_${GCP_ZONE}_${CLUSTER}"
  K=(kubectl --context "$CTX")
}

# Fails with the first missing tool. Skipped in a dry run, where the tools are stubs.
require_tools() {
  if dry; then
    echo "==> dry run: skipping the prerequisite checks ($*)"
    return
  fi
  echo "==> checking prerequisites"
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null || { echo "missing required tool: $tool" >&2; exit 1; }
  done
}

require_adc() {
  if dry; then echo "==> dry run: skipping the application-default credentials check"; return; fi
  gcloud auth application-default print-access-token >/dev/null 2>&1 ||
    { echo "no application-default credentials: run 'gcloud auth application-default login'" >&2; exit 1; }
}

tf_init() {
  echo "==> terraform init (state in gs://$TF_STATE_BUCKET)"
  terraform -chdir="$TF_DIR" init -input=false -backend-config="bucket=$TF_STATE_BUCKET"
}

# Succeeds when the GKE cluster exists.
cluster_exists() {
  gcloud container clusters describe "$CLUSTER" --zone "$GCP_ZONE" --project "$GCP_PROJECT" \
    --format='value(name)' >/dev/null 2>&1
}

get_credentials() {
  echo "==> fetching credentials for $CLUSTER (context $CTX)"
  gcloud container clusters get-credentials "$CLUSTER" --zone "$GCP_ZONE" --project "$GCP_PROJECT"
}

# Prints the gateway's public IP, or nothing if it has none yet.
gateway_ip() {
  "${K[@]}" -n shop get gateway shop -o jsonpath='{.status.addresses[0].value}' 2>/dev/null || true
}

if dry; then
  # A stub reads its stdin when a command would (-f -, /dev/stdin) so the writer of the pipe never
  # gets SIGPIPE, and shows the lines of a manifest that carry a substituted value. A password piped
  # from 'terraform output' never reaches it: terraform is a stub too and prints nothing on stdout.
  dry_stub() {
    echo "+ $*" >&2
    local a
    for a in "$@"; do
      if [ "$a" = - ] || [[ $a == */dev/stdin ]]; then
        grep -E '^ *(targetRevision|value):' >&2 || true
        break
      fi
    done
    return 0
  }
  terraform() { dry_stub terraform "$@"; }
  gcloud() { dry_stub gcloud "$@"; }
  kubectl() { dry_stub kubectl "$@"; }
  helm() { dry_stub helm "$@"; }
fi
