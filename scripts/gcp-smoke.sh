#!/usr/bin/env bash
# Runs scripts/smoke.sh against the GKE cluster: orders through the Gateway's public IP, Mailpit
# through a temporary port-forward. A Programmed Gateway can still answer 404 or 502 while the load
# balancer propagates or marks orders unhealthy, so it first waits (up to 10 minutes) for 2xx
# answers through the load balancer. Needs GCP_PROJECT; GCP_DRY_RUN=1 prints the commands instead.
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=lib/gcp.sh
source scripts/lib/gcp.sh

require_env GCP_PROJECT
require_tools kubectl gke-gcloud-auth-plugin curl

# Succeeds when the load balancer answers 2xx: once for a POST (the only 2xx route that needs no
# existing order; it places one ordinary order), then five times in a row for a GET of that order,
# so every front end the requests reach already serves the route.
wait_for_lb() { # url
  local url=$1 deadline=$((SECONDS + 600)) id="" ok=0
  echo "==> waiting for 2xx from orders through the load balancer ($url)"
  while [ "$ok" -lt 5 ]; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "SMOKE FAILED: no 2xx through the load balancer after 600 s; last answer:" >&2
      curl -sS -o /dev/null -w '%{http_code}\n' "$url/orders/${id:-00000000-0000-0000-0000-000000000000}" >&2 || true
      exit 1
    fi
    if [ -z "$id" ]; then
      id=$(curl -fsS -m 10 -X POST "$url/orders" -H 'Content-Type: application/json' \
        -d '{"customer_email":"smoke@example.local","items":[{"sku":"SKU-001","qty":1}]}' 2>/dev/null |
        sed -nE 's/.*"id":"([^"]+)".*/\1/p') || id=""
    elif curl -fsS -m 10 -o /dev/null "$url/orders/$id" 2>/dev/null; then
      ok=$((ok + 1))
      continue
    else
      ok=0
    fi
    sleep 5
  done
  echo "    orders answers through the load balancer"
}

pf=""
cleanup() { if [ -n "$pf" ]; then kill "$pf" 2>/dev/null || true; fi; }
trap cleanup EXIT

if dry; then
  ip='<gateway-ip>'
  gateway_ip >/dev/null
  echo "==> dry run: skipping the wait for 2xx through the load balancer"
  kubectl --context "$CTX" -n platform port-forward svc/mailpit 18025:8025
  echo "+ ORDERS_URL=http://$ip MAILPIT_URL=http://localhost:18025 ./scripts/smoke.sh" >&2
  echo "SMOKE OK (dry run: nothing was tested)"
  exit 0
fi

ip=$(gateway_ip)
[ -n "$ip" ] || { echo "SMOKE FAILED: gateway shop has no address (run make gcp-up)" >&2; exit 1; }
wait_for_lb "http://$ip"

kubectl --context "$CTX" -n platform port-forward svc/mailpit 18025:8025 >/dev/null 2>&1 &
pf=$!

for _ in $(seq 1 50); do
  curl -fsS -o /dev/null http://localhost:18025/api/v1/info 2>/dev/null && break
  sleep 0.2
done

ORDERS_URL="http://$ip" ORDERS_READY_PATH=/orders/00000000-0000-0000-0000-000000000000 \
  ORDERS_READY_BODY='"error":"not found"' MAILPIT_URL=http://localhost:18025 ./scripts/smoke.sh
