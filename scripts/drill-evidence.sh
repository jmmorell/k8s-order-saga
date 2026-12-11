#!/usr/bin/env bash
# Snapshots the kind cluster for a failure drill: drill-evidence.sh <drill> <during|after> writes
# docs/evidence/drills/<drill>/<phase>-<name>.txt. Every file starts with '# <UTC time> <command>'
# (one such line per command) so a postmortem can order the facts without guessing time zones.
# Files: apps, rollout, events, nodes, alerts, metrics, emails, scaledobjects (only when the KEDA
# CRD exists) and git. Prometheus and Mailpit are reached through temporary port-forwards, as in
# scripts/obs-check.sh and scripts/local-smoke.sh. Kind only; it changes nothing in the cluster.
set -euo pipefail

cd "$(dirname "$0")/.."

CTX=kind-order-saga
K=(kubectl --context "$CTX")
PROM=http://localhost:19090
MAILPIT=http://localhost:18025

fail() { echo "FAIL: $*" >&2; exit 1; }

[ "$#" -eq 2 ] || fail "usage: $0 <drill> <during|after>"
drill=$1
phase=$2
[[ "$drill" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || fail "invalid drill name '$drill'"
case "$phase" in
  during | after) ;;
  *) fail "phase must be during or after, not '$phase'" ;;
esac

out=docs/evidence/drills/$drill
mkdir -p "$out"

pfs=()
cleanup() {
  local p
  for p in ${pfs[@]+"${pfs[@]}"}; do kill "$p" 2>/dev/null || true; done
}
trap cleanup EXIT

# forward <namespace> <service> <local>:<remote> <ready URL>
forward() {
  "${K[@]}" -n "$1" port-forward "svc/$2" "$3" >/dev/null 2>&1 &
  pfs+=($!)
  for _ in $(seq 1 50); do
    curl -fsS -o /dev/null "$4" 2>/dev/null && return
    sleep 0.2
  done
  fail "$2 did not answer at $4"
}

# stamp <file> <command text>: appends '# <UTC ISO time> <command>'.
stamp() { printf '# %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$2" >>"$1"; }

# run <name> <command...>: appends the command's output (stderr included) to <phase>-<name>.txt.
run() {
  local f=$out/$phase-$1.txt
  shift
  stamp "$f" "$*"
  "$@" >>"$f" 2>&1 || echo "(exit status $?)" >>"$f"
}

# prom_query <PromQL>: prints the instant-query result, one series per line.
prom_query() {
  python3 - "$PROM" "$1" <<'PY'
import json, sys, urllib.parse, urllib.request
prom, expr = sys.argv[1:3]
url = prom + "/api/v1/query?" + urllib.parse.urlencode({"query": expr})
data = json.load(urllib.request.urlopen(url, timeout=20))
if data["status"] != "success":
    sys.exit("query failed: " + json.dumps(data))
result = data["data"]["result"]
if not result:
    print("(no series)")
for r in result:
    labels = ",".join(f'{k}="{v}"' for k, v in sorted(r["metric"].items()) if k != "__name__")
    print(f'{r["metric"].get("__name__", "")}{{{labels}}} = {r["value"][1]}')
PY
}

# FIRING and RESOLVED emails with their Created time, oldest first.
mailpit_alerts() {
  python3 - "$MAILPIT" <<'PY'
import json, sys, urllib.request
base = sys.argv[1]
data = json.load(urllib.request.urlopen(base + "/api/v1/messages?limit=500", timeout=20))
rows = [m for m in data.get("messages", []) if "FIRING" in m["Subject"] or "RESOLVED" in m["Subject"]]
if not rows:
    print("(no FIRING or RESOLVED emails)")
for m in sorted(rows, key=lambda m: m["Created"]):
    print(f'{m["Created"]}  {m["Subject"]}')
PY
}

rollout_history() {
  local d
  for d in $("${K[@]}" -n shop get deploy -o name); do
    echo "--- $d"
    "${K[@]}" -n shop rollout history "$d"
  done
}

echo "==> $out ($phase)"

run apps "${K[@]}" -n argocd get applications.argoproj.io \
  -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,REVISION:.status.sync.revision

f=$out/$phase-rollout.txt
stamp "$f" "kubectl -n shop get deploy,rs,pods -o wide"
"${K[@]}" -n shop get deploy,rs,pods -o wide >>"$f" 2>&1 || true
stamp "$f" "kubectl -n shop rollout history <every deployment>"
rollout_history >>"$f" 2>&1 || true

run events "${K[@]}" -n shop get events --sort-by=.metadata.creationTimestamp

f=$out/$phase-nodes.txt
stamp "$f" "kubectl get nodes -o wide"
"${K[@]}" get nodes -o wide >>"$f" 2>&1 || true
stamp "$f" "kubectl get pods -A -o wide"
"${K[@]}" get pods -A -o wide >>"$f" 2>&1 || true

forward observability kps-prometheus 19090:9090 "$PROM/-/ready"

f=$out/$phase-alerts.txt
stamp "$f" 'ALERTS{team="saga"}'
prom_query 'ALERTS{team="saga"}' >>"$f" 2>&1 || true

f=$out/$phase-metrics.txt
for q in 'sum by (result) (saga_payments_total)' \
  'sum by (result) (saga_inventory_operations_total)' \
  'sum by (status, reason) (saga_orders_completed_total)' \
  'saga:slo_good_ratio:rate5m'; do
  stamp "$f" "$q"
  prom_query "$q" >>"$f" 2>&1 || true
done

forward platform mailpit 18025:8025 "$MAILPIT/api/v1/info"

f=$out/$phase-emails.txt
stamp "$f" "Mailpit $MAILPIT/api/v1/messages (subjects containing FIRING or RESOLVED)"
mailpit_alerts >>"$f" 2>&1 || true

if "${K[@]}" get crd scaledobjects.keda.sh >/dev/null 2>&1; then
  run scaledobjects "${K[@]}" get scaledobject,hpa -n shop
fi

f=$out/$phase-git.txt
stamp "$f" "git log --oneline -8"
git log --oneline -8 >>"$f" 2>&1 || true
stamp "$f" "ARGOCD_REVISION of the root Application (spec.source.targetRevision, status.sync.revision)"
"${K[@]}" -n argocd get application root \
  -o jsonpath='ARGOCD_REVISION={.spec.source.targetRevision}{"\n"}synced={.status.sync.revision}{"\n"}' >>"$f" 2>&1 || true

echo "==> $(find "$out" -name "$phase-*.txt" | wc -l | tr -d ' ') files in $out"
