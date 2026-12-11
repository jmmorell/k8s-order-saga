#!/usr/bin/env bash
# Snapshots the kind cluster for a failure drill: drill-evidence.sh <drill> <during|after> writes
# docs/evidence/drills/<drill>/<phase>-<name>.txt. Every file starts with '# <UTC time> <command>'
# (one such line per command) so a postmortem can order the facts without guessing time zones.
# Files: apps, rollout, events (all namespaces, absolute UTC times; <nil> means that kind of event
# does not set the column), nodes (with condition transition times), alerts (ALERTS series and
# Prometheus's alerts with activeAt), metrics, emails, scaledobjects (only when the KEDA CRD exists)
# and git. Prometheus and Mailpit are reached through
# temporary port-forwards, as in scripts/obs-check.sh and scripts/local-smoke.sh. If a forward
# fails (for example the lost node ran it), the affected files say '(unreachable: ...)', the other
# files are still written and the exit status is 1. Kind only; it changes nothing in the cluster.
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

# forward <namespace> <service> <local>:<remote> <ready URL>: returns 1 and sets $reason when the
# service does not answer, so the caller can record it and go on.
reason=""
forward() {
  "${K[@]}" -n "$1" port-forward "svc/$2" "$3" >/dev/null 2>&1 &
  pfs+=($!)
  for _ in $(seq 1 50); do
    curl -fsS -o /dev/null "$4" 2>/dev/null && return 0
    sleep 0.2
  done
  reason="$2 in namespace $1 did not answer at $4"
  return 1
}

status=0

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

# prom_alerts: Prometheus's own view of the alerts labelled team=saga, with activeAt in UTC.
prom_alerts() {
  python3 - "$PROM" <<'PY'
import json, sys, urllib.request
data = json.load(urllib.request.urlopen(sys.argv[1] + "/api/v1/alerts", timeout=20))
rows = [a for a in data["data"]["alerts"] if a["labels"].get("team") == "saga"]
if not rows:
    print("(no alerts with team=saga)")
else:
    print("ALERTNAME  STATE  ACTIVEAT(UTC)  OTHER LABELS")
for a in sorted(rows, key=lambda a: a.get("activeAt", "")):
    extra = ",".join(f'{k}="{v}"' for k, v in sorted(a["labels"].items()) if k not in ("alertname", "team"))
    print(f'{a["labels"]["alertname"]}  {a["state"]}  {a.get("activeAt", "")}  {extra}')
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

run events "${K[@]}" get events -A --sort-by=.metadata.creationTimestamp \
  -o custom-columns=CREATED:.metadata.creationTimestamp,FIRST:.firstTimestamp,LAST:.lastTimestamp,EVENTTIME:.eventTime,NS:.metadata.namespace,REASON:.reason,KIND:.involvedObject.kind,OBJECT:.involvedObject.name,MESSAGE:.message

f=$out/$phase-nodes.txt
stamp "$f" "kubectl get nodes -o wide"
"${K[@]}" get nodes -o wide >>"$f" 2>&1 || true
stamp "$f" "kubectl get nodes (conditions with lastTransitionTime)"
"${K[@]}" get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{range .status.conditions[*]}  {.type}={.status} lastTransitionTime={.lastTransitionTime} reason={.reason}{"\n"}{end}{end}' >>"$f" 2>&1 || true
stamp "$f" "kubectl get pods -A -o wide"
"${K[@]}" get pods -A -o wide >>"$f" 2>&1 || true

prom_up=1
if ! forward observability kps-prometheus 19090:9090 "$PROM/-/ready"; then
  prom_up=0
  status=1
  echo "WARN: $reason" >&2
fi

# prom_section <file> <label> <command...>: stamps, then the output, or the reason it is missing.
prom_section() {
  local f=$1 label=$2
  shift 2
  stamp "$f" "$label"
  if [ "$prom_up" = 1 ]; then
    "$@" >>"$f" 2>&1 || true
  else
    echo "(unreachable: $reason)" >>"$f"
  fi
}

f=$out/$phase-alerts.txt
prom_section "$f" 'ALERTS{team="saga"}' prom_query 'ALERTS{team="saga"}'
prom_section "$f" "Prometheus $PROM/api/v1/alerts (team=saga)" prom_alerts

f=$out/$phase-metrics.txt
for q in 'sum by (result) (saga_payments_total)' \
  'sum by (result) (saga_inventory_operations_total)' \
  'sum by (status, reason) (saga_orders_completed_total)' \
  'saga:slo_good_ratio:rate5m'; do
  prom_section "$f" "$q" prom_query "$q"
done

mail_up=1
if ! forward platform mailpit 18025:8025 "$MAILPIT/api/v1/info"; then
  mail_up=0
  status=1
  echo "WARN: $reason" >&2
fi

f=$out/$phase-emails.txt
stamp "$f" "Mailpit $MAILPIT/api/v1/messages (subjects containing FIRING or RESOLVED)"
if [ "$mail_up" = 1 ]; then
  mailpit_alerts >>"$f" 2>&1 || true
else
  echo "(unreachable: $reason)" >>"$f"
fi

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
test "$status" -eq 0
