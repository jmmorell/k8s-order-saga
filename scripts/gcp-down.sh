#!/usr/bin/env bash
# Destroys the GKE cluster and the Cloud SQL instance, leaving nothing billable behind (ADR 0011).
# The GKE Gateway controller creates forwarding rules, backend services and NEGs that Terraform
# does not know about, and the NATS PVC is a persistent disk that outlives the cluster. So, while
# the cluster still exists, this deletes the Gateway and the PVCs and waits until their Google
# resources are gone; then it runs terraform destroy; last, it lists the compute and SQL resources
# left in the project and fails if there are any (also after a failed destroy). Prints GCP CLEAN.
# Safe to re-run after a partial destroy: without a cluster the Kubernetes part is skipped, but it
# stops if the Gateway's load balancer, NEGs or PVC disks are still there. Needs GCP_PROJECT and
# TF_STATE_BUCKET; GCP_DRY_RUN=1 prints the commands instead.
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=lib/gcp.sh
source scripts/lib/gcp.sh

require_env GCP_PROJECT TF_STATE_BUCKET
require_tools gcloud gke-gcloud-auth-plugin terraform kubectl helm
require_adc

# What the Gateway and the PVCs leave in Compute Engine: the load balancer's forwarding rules
# (GKE Gateway names start with gkegw), the zonal NEGs in the cluster's VPC, and the PVC disks.
# Fails if gcloud fails, so an error is never taken for "nothing left".
lb_and_disk_leftovers() {
  gcloud compute forwarding-rules list --project "$GCP_PROJECT" --filter='name~^gkegw' \
    --format='value(name)' || return 1
  gcloud compute network-endpoint-groups list --project "$GCP_PROJECT" \
    --filter="network~/networks/${CLUSTER}\$" --format='value(name)' || return 1
  gcloud compute disks list --project "$GCP_PROJECT" --filter='name~^pvc-' \
    --format='value(name)' || return 1
}

# Without a cluster, nothing deletes what the Gateway controller left: those forwarding rules and
# NEGs block terraform destroy (the network is in use). So list them and stop, with the commands
# to delete them by hand in dependency order (tour section 10.1). Nothing is deleted automatically.
check_orphans() {
  echo "==> checking for a load balancer, NEGs or PVC disks left without a cluster"
  local left
  left=$(lb_and_disk_leftovers) || { echo "gcloud failed listing LB/NEG/disk resources" >&2; exit 1; }
  [ -n "$left" ] || return 0
  cat >&2 <<MSG
The cluster is gone but these are still in project $GCP_PROJECT:
$(printf '%s\n' "$left" | sed 's/^/  /')
Nothing will delete them now. Delete them by hand, in this order (list the gkegw ones of each
kind with: gcloud compute <kind> list --project $GCP_PROJECT --filter='name~^gkegw'):
  gcloud compute forwarding-rules delete <gkegw...> --global --project $GCP_PROJECT
  gcloud compute target-http-proxies delete <gkegw...> --global --project $GCP_PROJECT
  gcloud compute url-maps delete <gkegw...> --global --project $GCP_PROJECT
  gcloud compute backend-services delete <gkegw...> --global --project $GCP_PROJECT
  gcloud compute health-checks delete <gkegw...> --global --project $GCP_PROJECT
  gcloud compute network-endpoint-groups delete <name> --zone $GCP_ZONE --project $GCP_PROJECT
  gcloud compute disks delete <pvc-...> --zone $GCP_ZONE --project $GCP_PROJECT
Then run make gcp-down again.
MSG
  exit 1
}

delete_cluster_resources() {
  echo "==> deleting the gateway (the load balancer and its NEGs go with it)"
  "${K[@]}" -n shop delete httproute/orders gateway/shop --ignore-not-found --wait --timeout=600s
  # The Gateway controller annotates Service orders with cloud.google.com/neg and does not remove
  # it, so the NEG controller keeps the NEG; dropping the annotation lets it delete the NEG.
  if dry || "${K[@]}" -n shop get service/orders >/dev/null 2>&1; then
    "${K[@]}" -n shop annotate service/orders cloud.google.com/neg-
  fi
  # The HealthCheckPolicy CRD exists only once GKE's Gateway setup finished; without it, skip.
  local resources
  resources=$("${K[@]}" api-resources -o name)
  if dry || grep -q '^healthcheckpolicies\.' <<<"$resources"; then
    "${K[@]}" -n shop delete healthcheckpolicy/orders --ignore-not-found --wait --timeout=120s
  fi
  # NATS (helm, not Argo CD) holds the only PVC; with its pod gone the PVC can go, and with
  # reclaimPolicy Delete its disk goes too.
  echo "==> deleting the PVCs (their persistent disks go with them)"
  helm uninstall nats --kube-context "$CTX" -n platform --ignore-not-found --wait
  # Plan B's in-cluster Postgres (tour section 9): its PVC would wait forever on its pod.
  "${K[@]}" -n platform delete statefulset postgres --ignore-not-found --wait --timeout=300s
  "${K[@]}" delete pvc --all -A --wait --timeout=300s

  echo "==> waiting until the load balancer, NEGs and PVC disks are gone (up to 10 minutes)"
  if dry; then
    lb_and_disk_leftovers
    return
  fi
  local deadline=$((SECONDS + 600)) left
  while :; do
    left=$(lb_and_disk_leftovers) || { echo "gcloud failed listing LB/NEG/disk resources" >&2; exit 1; }
    [ -n "$left" ] || break
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "still present after 600 s:" >&2
      echo "$left" >&2
      exit 1
    fi
    sleep 15
  done
}

# Fails with the list of every cluster, compute or SQL resource left in the project, and of the
# firewall rules left in the order-saga network (they keep the network from being deleted).
check_clean() {
  echo "==> checking the project for leftovers"
  local kind list leftovers="" filter
  for kind in "container clusters" "compute instances" "sql instances" "compute forwarding-rules" \
    "compute addresses" "compute disks" "compute network-endpoint-groups" "compute firewall-rules"; do
    filter=()
    if [ "$kind" = "compute firewall-rules" ]; then filter=(--filter="network~/networks/${CLUSTER}\$"); fi
    # shellcheck disable=SC2086 # kind is two words on purpose
    list=$(gcloud $kind list --project "$GCP_PROJECT" ${filter[@]+"${filter[@]}"} --format='value(name)')
    if [ -n "$list" ]; then
      leftovers+="$kind:"$'\n'"  ${list//$'\n'/$'\n'  }"$'\n'
    fi
  done
  if [ -n "$leftovers" ]; then
    echo "GCP NOT CLEAN, still in project $GCP_PROJECT:" >&2
    printf '%s' "$leftovers" >&2
    exit 1
  fi
  if dry; then
    echo "GCP CLEAN (dry run: nothing was checked)"
  else
    echo "GCP CLEAN"
  fi
}

tf_init
if cluster_exists; then
  get_credentials
  delete_cluster_resources
else
  echo "==> cluster $CLUSTER does not exist; skipping the Kubernetes cleanup"
  check_orphans
fi
echo "==> terraform destroy (project $GCP_PROJECT)"
# A failed destroy still gets the leftover check (which fails by itself if anything is left).
rc=0
terraform -chdir="$TF_DIR" destroy -input=false -auto-approve -var "project_id=$GCP_PROJECT" || rc=$?
if [ "$rc" -ne 0 ]; then
  echo "terraform destroy failed (exit $rc); listing leftovers, then failing" >&2
fi
check_clean
if [ "$rc" -ne 0 ]; then
  echo "fix the terraform error above and run make gcp-down again" >&2
fi
exit "$rc"
