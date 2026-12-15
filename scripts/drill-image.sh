#!/usr/bin/env bash
# Builds the checked-out code of one service as <image.repository>:drill-<short-sha>, loads it
# into the kind cluster and points deploy/local/values/<service>.yaml at it: drill-image.sh <service>.
# The tag is for failure drills on kind only. It is never pushed: the image exists on the laptop and
# on the kind nodes, not on GHCR, so the values file must never reach main with this tag (the drill
# tour reverts it). Needs a clean working tree so the tag names the exact code that was built. Does
# not commit; it prints the git commands to run next.
set -euo pipefail

cd "$(dirname "$0")/.."

CLUSTER=order-saga
SERVICES="orders inventory payments notifications loadgen"

fail() { echo "FAIL: $*" >&2; exit 1; }

[ "$#" -eq 1 ] || fail "usage: $0 <service> (one of: $SERVICES)"
svc=$1
case " $SERVICES " in
  *" $svc "*) ;;
  *) fail "unknown service '$svc' (one of: $SERVICES)" ;;
esac

[ -z "$(git status --porcelain)" ] || fail "the working tree is not clean; commit or stash first, so the tag names the code that was built"

values=deploy/local/values/$svc.yaml
[ -f "$values" ] || fail "$values does not exist"

# Prints <image.repository> from the values file (same parse as scripts/local-up.sh).
repository() {
  awk '/^image:[[:space:]]*$/ {f=1; next} f && /^[^[:space:]#]/ {f=0}
    f && $1 == "repository:" {r=$2}
    END {gsub(/"/, "", r); if (r == "") exit 1; print r}' "$values" ||
    fail "$values: no image.repository"
}

# Line number of '  tag: ...' inside the top-level 'image:' block (same shape as bump-image-tag.sh).
tag_lines() {
  awk '/^image:[[:space:]]*$/ {f=1; next} f && /^[^[:space:]#]/ {f=0} f && /^  tag:/ {print NR}' "$values"
}

n=$(tag_lines | wc -l | tr -d ' ')
[ "$n" -eq 1 ] || fail "$values: expected exactly one 'tag:' line under 'image:', found $n"

tag=drill-$(git rev-parse --short HEAD)
ref=$(repository):$tag

echo "==> building $ref (host architecture)"
docker build -q --build-arg SERVICE="$svc" -t "$ref" . >/dev/null
echo "==> loading $ref into kind cluster $CLUSTER"
kind load docker-image --name "$CLUSTER" "$ref"

line=$(tag_lines)
tmp=$(mktemp)
awk -v n="$line" -v new="  tag: \"$tag\"" 'NR == n {print new; next} {print}' "$values" >"$tmp"
cat "$tmp" >"$values"
rm -f "$tmp"

echo "image.tag = \"$tag\" in $values"
echo
echo "Next, to roll it out through Argo CD:"
echo "  git add $values"
echo "  git commit -m 'chore($svc): roll out $tag'"
echo "  git push"
