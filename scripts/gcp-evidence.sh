#!/usr/bin/env bash
# Writes the evidence of the GKE run to docs/evidence/gcp/*.txt: nodes, pods by namespace, the
# Argo CD Applications, the gateway, an excerpt of the Cloud SQL proxy log, the smoke output and
# 'terraform state list'. The project ID is replaced with <project> in every file, and the script
# fails if a file still holds it or the database password. Needs GCP_PROJECT and the Terraform
# working directory that gcp-up initialised; GCP_DRY_RUN=1 prints the commands instead.
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=lib/gcp.sh
source scripts/lib/gcp.sh

require_env GCP_PROJECT
require_tools kubectl terraform curl

OUT=docs/evidence/gcp

redact() { sed "s/${GCP_PROJECT}/<project>/g"; }

# save <name> <command...>: runs the command and writes its output, redacted, to $OUT/<name>.txt.
save() {
  local name=$1
  shift
  echo "==> $OUT/$name.txt"
  if dry; then
    "$@" >/dev/null
    return
  fi
  { echo "\$ $*"; "$@" 2>&1; } | redact >"$OUT/$name.txt"
}

proxy_logs() {
  local svc
  for svc in orders inventory payments; do
    echo "--- $svc"
    "${K[@]}" -n shop logs "deployment/$svc" -c cloud-sql-proxy --tail=20
  done
}

mkdir -p "$OUT"
save nodes "${K[@]}" get nodes -o wide
save pods "${K[@]}" get pods -A -o wide --sort-by=.metadata.namespace
save applications "${K[@]}" -n argocd get applications.argoproj.io
save gateway "${K[@]}" -n shop get gateway,httproute,healthcheckpolicy -o wide
save proxy-log proxy_logs
save smoke scripts/gcp-smoke.sh
save terraform-state terraform -chdir="$TF_DIR" state list

if dry; then
  echo "==> dry run: no evidence written"
  exit 0
fi

# The redaction must have caught every occurrence; the password must never have been there. The
# password is passed to grep as a pattern file, so it is not in any command line.
if grep -rlF -- "$GCP_PROJECT" "$OUT"/*.txt; then
  echo "the files above still contain the project ID" >&2
  exit 1
fi
if grep -rlF -f <(terraform -chdir="$TF_DIR" output -raw db_password) "$OUT"/*.txt; then
  echo "the files above contain the database password" >&2
  exit 1
fi
echo "EVIDENCE OK ($OUT)"
