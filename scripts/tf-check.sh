#!/usr/bin/env bash
# Offline check of infra/gcp with the pinned Terraform image: init without the backend, fmt -check,
# validate. Calls no GCP API and needs no credentials. Needs docker. Prints TF OK.
set -euo pipefail

cd "$(dirname "$0")/.."
. ./deploy/local/versions.env

fail() { echo "FAIL: $*" >&2; exit 1; }

[ -d infra/gcp ] || fail "infra/gcp does not exist"

# The container runs as the caller's uid so files it writes (.terraform/) belong to the caller; HOME
# and the plugin cache stay inside the container. .terraform/ is git-ignored.
tf() {
  docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -e TF_IN_AUTOMATION=1 \
    -v "$PWD/infra/gcp:/work" -w /work "$TERRAFORM_IMAGE" "$@"
}

tf init -backend=false -input=false
tf fmt -check -recursive
tf validate

echo "TF OK"
