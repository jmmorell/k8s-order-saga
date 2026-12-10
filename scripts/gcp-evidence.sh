#!/usr/bin/env bash
# Writes the evidence of the GKE run to docs/evidence/gcp/*.txt: nodes, pods by namespace, the
# Argo CD Applications, the gateway, an excerpt of the Cloud SQL proxy log, the smoke output and
# 'terraform state list'. The project ID is replaced with <project> in every file; a file that
# still holds it or the database password is removed and the script fails. Needs GCP_PROJECT and
# the Terraform working directory that gcp-up initialised; GCP_DRY_RUN=1 prints the commands instead.
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=lib/gcp.sh
source scripts/lib/gcp.sh

require_env GCP_PROJECT
require_tools kubectl gke-gcloud-auth-plugin terraform curl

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

dry || mkdir -p "$OUT"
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

# leak_check <what> <grep pattern args...>: adds every evidence file that matches to $leaks; a
# grep error (not "no match") fails at once. The files are removed only after both checks ran.
leaks=""
leak_check() {
  local what=$1 files rc=0
  shift
  files=$(grep -lF "$@" "$OUT"/*.txt) || rc=$?
  case $rc in
    0)
      echo "these files contain the $what:" >&2
      echo "$files" >&2
      leaks+="$files"$'\n'
      ;;
    1) ;;
    *)
      echo "grep failed while checking the evidence for the $what" >&2
      exit 1
      ;;
  esac
}

# The redaction must have caught every occurrence; the password must never have been there. The
# password goes to grep as a pattern file from a variable (printf is a builtin), so it is not in
# any command line; an empty terraform output would make the check pass vacuously, so it fails.
pw=$(terraform -chdir="$TF_DIR" output -raw db_password)
if [ -z "$pw" ]; then
  echo "terraform output db_password is empty; cannot check the evidence for it" >&2
  exit 1
fi
leak_check "project ID" -- "$GCP_PROJECT"
leak_check "database password" -f <(printf '%s\n' "$pw")
if [ -n "$leaks" ]; then
  while IFS= read -r f; do
    [ -z "$f" ] || rm -f -- "$f"
  done <<<"$leaks"
  echo "EVIDENCE FAILED: the files above were removed; fix the cause and re-run" >&2
  exit 1
fi
echo "EVIDENCE OK ($OUT)"
