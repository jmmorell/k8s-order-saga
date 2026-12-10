#!/usr/bin/env bash
# Destroys the GKE cluster and the Cloud SQL instance, leaving nothing billable behind (ADR 0011).
# The GKE Gateway controller creates forwarding rules, backend services and NEGs that Terraform
# does not know about, and the NATS PVC is a persistent disk that outlives the cluster. So, while
# the cluster still exists, this deletes the Gateway and the PVCs and waits until their Google
# resources are gone; then it runs terraform destroy; last, it lists the compute and SQL resources
# left in the project and fails if there are any. Prints GCP CLEAN. Safe to re-run after a partial
# destroy (without a cluster the Kubernetes part is skipped). Needs GCP_PROJECT and
# TF_STATE_BUCKET; GCP_DRY_RUN=1 prints the commands instead.
set -euo pipefail

cd "$(dirname "$0")/.."
# shellcheck source=lib/gcp.sh
source scripts/lib/gcp.sh

require_env GCP_PROJECT TF_STATE_BUCKET
require_tools gcloud terraform kubectl helm
require_adc

# What the Gateway and the PVCs leave in Compute Engine: the load balancer's forwarding rules
# (GKE Gateway names start with gkegw), the zonal NEGs in the cluster's VPC, and the PVC disks.
lb_and_disk_leftovers() {
  gcloud compute forwarding-rules list --project "$GCP_PROJECT" --filter='name~^gkegw' --format='value(name)'
  gcloud compute network-endpoint-groups list --project "$GCP_PROJECT" \
    --filter="network~/networks/${CLUSTER}\$" --format='value(name)'
  gcloud compute disks list --project "$GCP_PROJECT" --filter='name~^pvc-' --format='value(name)'
}

delete_cluster_resources() {
  echo "==> deleting the gateway (the load balancer and its NEGs go with it)"
  "${K[@]}" -n shop delete httproute/orders healthcheckpolicy/orders gateway/shop \
    --ignore-not-found --wait --timeout=600s
  # NATS (helm, not Argo CD) holds the only PVC; with its pod gone the PVC can go, and with
  # reclaimPolicy Delete its disk goes too.
  echo "==> deleting the PVCs (their persistent disks go with them)"
  helm uninstall nats --kube-context "$CTX" -n platform --ignore-not-found --wait
  "${K[@]}" delete pvc --all -A --wait --timeout=300s

  echo "==> waiting until the load balancer, NEGs and PVC disks are gone (up to 10 minutes)"
  if dry; then
    lb_and_disk_leftovers
    return
  fi
  local deadline=$((SECONDS + 600)) left
  while left=$(lb_and_disk_leftovers); [ -n "$left" ]; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "still present after 600 s:" >&2
      echo "$left" >&2
      exit 1
    fi
    sleep 15
  done
}

# Fails with the list of every compute or SQL resource left in the project.
check_clean() {
  echo "==> checking the project for leftovers"
  local kind list leftovers=""
  for kind in "compute instances" "sql instances" "compute forwarding-rules" "compute addresses" \
    "compute disks" "compute network-endpoint-groups"; do
    # shellcheck disable=SC2086 # kind is two words on purpose
    list=$(gcloud $kind list --project "$GCP_PROJECT" --format='value(name)')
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
fi
echo "==> terraform destroy (project $GCP_PROJECT)"
terraform -chdir="$TF_DIR" destroy -input=false -auto-approve -var "project_id=$GCP_PROJECT"
check_clean
