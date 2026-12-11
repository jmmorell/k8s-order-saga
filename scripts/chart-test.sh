#!/usr/bin/env bash
# Offline test of charts/service, charts/saga-observability and deploy/argocd/apps: lint, schema
# validation and a few structural assertions on the rendered manifests. Needs helm, kubeconform
# and ruby (YAML parsing), no cluster.
set -euo pipefail

cd "$(dirname "$0")/.."

chart=charts/service
services="orders inventory payments notifications loadgen"

fail() { echo "FAIL: $*" >&2; exit 1; }

render() { # render <service> [extra helm args...]
  local svc=$1; shift
  helm template "$svc" "$chart" --namespace shop -f "deploy/local/values/$svc.yaml" "$@"
}

# expect <service> <fixed string> — the string must appear in the rendered output.
expect() {
  grep -qF -- "$2" <<<"$3" || fail "$1: rendered manifest lacks '$2'"
}

for svc in $services; do
  echo "== $svc"
  helm lint --strict "$chart" -f "deploy/local/values/$svc.yaml"

  out=$(render "$svc")
  kubeconform -strict -summary -skip ScaledObject <<<"$out" # no ScaledObject schema offline

  for s in "readOnlyRootFilesystem: true" "runAsNonRoot: true" \
    "allowPrivilegeEscalation: false" "startupProbe:" "livenessProbe:" "readinessProbe:" \
    "path: /healthz" "path: /readyz" "failureThreshold: 24" "timeoutSeconds: 3" \
    "preStop:" "seconds: 5" "requests:" "limits:" "kind: Deployment" \
    "kind: Service" "kind: ServiceAccount" "- name: HTTP_ADDR"; do
    expect "$svc" "$s" "$out"
  done

  # The local values point every service at the Collector.
  for s in "- name: POD_NAME" "fieldPath: metadata.name" "- name: POD_NAMESPACE" \
    "fieldPath: metadata.namespace" "- name: OTEL_EXPORTER_OTLP_ENDPOINT" \
    'value: "http://otel-collector.observability.svc.cluster.local:4318"' \
    "- name: OTEL_SERVICE_NAME" "value: \"$svc\"" \
    'value: "k8s.pod.name=$(POD_NAME),k8s.namespace.name=$(POD_NAMESPACE)"' \
    "- name: OTEL_METRIC_EXPORT_INTERVAL" 'value: "15000"'; do
    expect "$svc" "$s" "$out"
  done
  # No ServiceAccount token, on the ServiceAccount and on the pod (ADR 0009).
  sa=$(render "$svc" --show-only templates/serviceaccount.yaml)
  grep -qx 'automountServiceAccountToken: false' <<<"$sa" ||
    fail "$svc: ServiceAccount lacks automountServiceAccountToken: false"
  deploy=$(render "$svc" --show-only templates/deployment.yaml)
  grep -qx '      automountServiceAccountToken: false' <<<"$deploy" ||
    fail "$svc: pod spec lacks automountServiceAccountToken: false"
  # The pod-level securityContext: the block at the pod spec's indentation (6 spaces).
  podsc=$(awk '/^      securityContext:$/ {f=1; next} f && /^        / {print; next} f {exit}' <<<"$deploy")
  for s in "runAsNonRoot: true" "runAsUser: 65532" "runAsGroup: 65532" "seccompProfile:" "type: RuntimeDefault"; do
    grep -qF -- "$s" <<<"$podsc" || fail "$svc: pod securityContext lacks '$s'"
  done

  pod=$(awk '/- name: POD_NAME$/ {print NR; exit}' <<<"$out")
  attrs=$(awk '/- name: OTEL_RESOURCE_ATTRIBUTES/ {print NR; exit}' <<<"$out")
  [ -n "$pod" ] && [ -n "$attrs" ] || fail "$svc: POD_NAME or OTEL_RESOURCE_ATTRIBUTES env entry missing"
  [ "$pod" -lt "$attrs" ] || fail "$svc: POD_NAME must be listed before OTEL_RESOURCE_ATTRIBUTES"
done

# Without otel.endpoint nothing OpenTelemetry-related is rendered.
plain=$(render orders --set otel.endpoint=)
for s in OTEL_ POD_NAME POD_NAMESPACE; do
  if grep -qF -- "$s" <<<"$plain"; then fail "orders: '$s' rendered with an empty otel.endpoint"; fi
done

orders=$(render orders)
expect orders "replicas: 2" "$orders"

# A stalled rollout is reported after progressDeadlineSeconds (default 180, overridable).
expect orders "progressDeadlineSeconds: 180" "$orders"
expect orders "progressDeadlineSeconds: 60" "$(render orders --set progressDeadlineSeconds=60)"

# KEDA (ADR 0012): payments scales on its NATS consumer lag; with a ScaledObject the Deployment
# carries no replicas, so Argo CD and KEDA do not fight over it. orders keeps a fixed count.
echo "== keda"
payments=$(render payments)
# No ScaledObject schema offline; its fields are asserted below.
kubeconform -strict -summary -skip ScaledObject <<<"$payments"
so=$(ruby -ryaml -e '
  docs = YAML.load_stream($stdin.read).select { |d| d }
  sos = docs.select { |d| d["kind"] == "ScaledObject" }
  abort "#{sos.size} ScaledObjects" unless sos.size == 1
  s = sos[0]["spec"]; t = s["triggers"]
  abort "#{t.size} triggers" unless t.size == 1
  m = t[0]["metadata"]
  d = docs.find { |x| x["kind"] == "Deployment" }
  puts [s["scaleTargetRef"]["name"], s["minReplicaCount"], s["maxReplicaCount"], s["pollingInterval"],
        s["cooldownPeriod"], t[0]["type"], m["natsServerMonitoringEndpoint"], m["account"], m["stream"],
        m["consumer"], m["lagThreshold"].inspect, d["spec"].key?("replicas")].join(" ")' <<<"$payments") ||
  fail "payments: ScaledObject: $so"
[ "$so" = 'payments 1 3 10 60 nats-jetstream nats.platform.svc.cluster.local:8222 $G INVENTORY payments "10" false' ] ||
  fail "payments: unexpected ScaledObject or Deployment replicas: $so"
if grep -qF -- "kind: ScaledObject" <<<"$orders"; then fail "orders: ScaledObject rendered without keda.enabled"; fi

pw=$(awk '/- name: POSTGRES_PASSWORD/ {print NR; exit}' <<<"$orders")
db=$(awk '/- name: DATABASE_URL/ {print NR; exit}' <<<"$orders")
[ -n "$pw" ] && [ -n "$db" ] || fail "orders: POSTGRES_PASSWORD or DATABASE_URL env entry missing"
[ "$pw" -lt "$db" ] || fail "orders: POSTGRES_PASSWORD must be listed before DATABASE_URL"
expect orders '$(POSTGRES_PASSWORD)' "$orders"

if helm template orders "$chart" --namespace shop >/dev/null 2>&1; then
  fail "rendering without image.repository should fail"
fi

# Cloud SQL Auth Proxy sidecar (day 5): off by default, on in the GCP overlay (ADR 0011).
echo "== cloud sql proxy"
gcp=deploy/gcp/values
proxy_image=$(sed -n 's/^CLOUD_SQL_PROXY_IMAGE=//p' deploy/local/versions.env)
[ -n "$proxy_image" ] || fail "versions.env lacks CLOUD_SQL_PROXY_IMAGE"
grep -qxF "  image: $proxy_image" <(awk '/^cloudSqlProxy:/ {f=1; next} f && /^[^ ]/ {exit} f' "$chart/values.yaml") ||
  fail "chart default cloudSqlProxy.image differs from CLOUD_SQL_PROXY_IMAGE in versions.env"
# Local: no initContainers at all.
if grep -qF -- "initContainers:" <<<"$orders"; then fail "orders: initContainers rendered without the GCP overlay"; fi
gcpout=$(helm template orders "$chart" --namespace shop -f deploy/local/values/orders.yaml \
  -f "$gcp/orders.yaml" --set cloudSqlProxy.instance=p:r:i)
kubeconform -strict -summary <<<"$gcpout"
init=$(ruby -ryaml -e '
  d = YAML.load_stream($stdin.read).find { |x| x["kind"] == "Deployment" }
  c = d["spec"]["template"]["spec"]["initContainers"].find { |x| x["name"] == "cloud-sql-proxy" }
  puts c["restartPolicy"], c["image"], c["args"].join(" "), c["securityContext"].to_a.sort.inspect' <<<"$gcpout")
[ "$(sed -n 1p <<<"$init")" = Always ] || fail "orders: cloud-sql-proxy is not a native sidecar (restartPolicy: Always)"
[ "$(sed -n 2p <<<"$init")" = "$proxy_image" ] || fail "orders: cloud-sql-proxy image is not CLOUD_SQL_PROXY_IMAGE"
for s in --port=5432 --address=127.0.0.1 p:r:i; do
  grep -qwF -- "$s" <<<"$(sed -n 3p <<<"$init")" || fail "orders: cloud-sql-proxy args lack '$s'"
done
for s in 'runAsNonRoot", true' 'readOnlyRootFilesystem", true' 'allowPrivilegeEscalation", false' \
  'capabilities", {"drop"=>["ALL"]}' 'seccompProfile", {"type"=>"RuntimeDefault"}'; do
  grep -qF -- "$s" <<<"$(sed -n 4p <<<"$init")" || fail "orders: cloud-sql-proxy securityContext lacks '$s'"
done
expect orders "@127.0.0.1:5432/orders?sslmode=disable&pool_max_conns=4" "$gcpout"
for svc in inventory payments; do
  o=$(helm template "$svc" "$chart" --namespace shop -f "deploy/local/values/$svc.yaml" -f "$gcp/$svc.yaml" \
    --set cloudSqlProxy.instance=p:r:i)
  kubeconform -strict -summary -skip ScaledObject <<<"$o"
  expect "$svc" "- name: cloud-sql-proxy" "$o"
  expect "$svc" "@127.0.0.1:5432/$svc?sslmode=disable&pool_max_conns=4" "$o"
done
# Enabled without an instance: a clear error.
err=$(helm template orders "$chart" --namespace shop -f deploy/local/values/orders.yaml -f "$gcp/orders.yaml" 2>&1) &&
  fail "orders: rendering the proxy without an instance should fail"
grep -qF "cloudSqlProxy.instance is required" <<<"$err" || fail "orders: unclear error without an instance: $err"

# kube-prometheus-stack on GKE: the local values plus the GCP overlay still render.
echo "== kube-prometheus-stack gcp overlay"
for f in deploy/local/values/kube-prometheus-stack.yaml "$gcp/kube-prometheus-stack.yaml"; do
  [ -f "$f" ] || fail "missing $f"
done
if helm repo list 2>/dev/null | grep -q '^prometheus-community'; then
  # shellcheck source=../deploy/local/versions.env
  . deploy/local/versions.env
  kps=$(helm template kps prometheus-community/kube-prometheus-stack --version "$KUBE_PROMETHEUS_STACK_VERSION" \
    -f deploy/local/values/kube-prometheus-stack.yaml -f "$gcp/kube-prometheus-stack.yaml" 2>&1) ||
    fail "kube-prometheus-stack does not render with the GCP overlay: $kps"
  for s in kube-scheduler kube-controller-manager kube-etcd kube-proxy; do
    if grep -qF -- "name: kps-$s" <<<"$kps"; then fail "kube-prometheus-stack: kps-$s rendered with the GCP overlay"; fi
  done
else
  echo "(skipped: helm repo prometheus-community not added)"
fi

# charts/saga-observability: dashboards and rules for kube-prometheus-stack.
echo "== saga-observability"
obs=charts/saga-observability
helm lint --strict "$obs"
out=$(helm template saga-observability "$obs" --namespace observability)
# No PrometheusRule schema offline; its content is checked against the rule file below.
kubeconform -strict -summary -skip PrometheusRule <<<"$out"
for s in "kind: PrometheusRule" "kind: ConfigMap" 'grafana_dashboard: "1"' "saga.json: |-"; do
  expect saga-observability "$s" "$out"
done
# The PrometheusRule spec is the rule file unchanged, so promtool tests what ships.
# (Blank lines are ignored: helm's indent leaves a trailing one.)
rule=$(helm template saga-observability "$obs" --namespace observability \
  --show-only templates/prometheusrule.yaml | sed '1,/^spec:$/d; s/^  //; /^$/d')
diff <(sed '/^$/d' "$obs/rules/saga.rules.yaml") <(echo "$rule") >/dev/null ||
  fail "saga-observability: PrometheusRule spec differs from rules/saga.rules.yaml"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["uid"]=="saga" and d["title"]=="Order saga"' \
  "$obs/dashboards/saga.json" || fail "saga-observability: dashboards/saga.json is not the Order saga dashboard"

# deploy/argocd/apps: the app-of-apps chart (ADR 0010). One Argo CD Application per workload
# piece, every one pointing at the same repo and revision, with automated sync, prune and
# self-heal, and none of them creating a namespace (local-up.sh owns those).
echo "== argocd apps"
apps=deploy/argocd/apps
repo=https://github.com/jmmorell/k8s-order-saga.git
helm lint --strict "$apps"
out=$(helm template apps "$apps" --namespace argocd)
# No Application schema offline; the structure is asserted below.
kubeconform -strict -summary -skip Application <<<"$out"

# Prints one line per Application: name, namespace, repo, revision, path, release, destination
# namespace, value files, prune, selfHeal, CreateNamespace option.
app_table() {
  ruby -ryaml -e '
    YAML.load_stream($stdin.read).each do |d|
      next unless d.is_a?(Hash) && d["kind"] == "Application"
      s = d["spec"]; src = s["source"]; h = src["helm"] || {}
      auto = (s["syncPolicy"] || {})["automated"] || {}
      opts = (s["syncPolicy"] || {})["syncOptions"] || []
      files = (h["valueFiles"] || []).join(",")
      puts [d["metadata"]["name"], d["metadata"]["namespace"] || "-", src["repoURL"],
            src["targetRevision"], src["path"], h["releaseName"] || "-",
            s["destination"]["namespace"] || "-", files.empty? ? "-" : files,
            auto["prune"] == true, auto["selfHeal"] == true,
            opts.any? { |o| o.start_with?("CreateNamespace=true") }].join(" ")
    end'
}

table=$(app_table <<<"$out")
[ "$(wc -l <<<"$table")" -eq 7 ] || fail "argocd apps: expected 7 Applications, got:"$'\n'"$table"
# expect_app <name> <path> <release> <destination namespace> <value files>
expect_app() {
  local want="$1 argocd $repo main $2 $3 $4 $5 true true false"
  grep -qxF -- "$want" <<<"$table" || fail "argocd apps: no Application '$want' in:"$'\n'"$table"
}
for svc in $services; do
  expect_app "svc-$svc" charts/service "$svc" shop "../../deploy/local/values/$svc.yaml"
done
expect_app saga-observability charts/saga-observability saga-observability observability -
expect_app policies deploy/local/policies - - -
# Every value file an Application names exists, relative to its chart.
for f in $(awk '$8 != "-" {print $5 "/" $8}' <<<"$table" | tr ',' '\n'); do
  [ -f "$f" ] || fail "argocd apps: value file $f does not exist"
done
# The revision value reaches every Application.
rev=$(helm template apps "$apps" --namespace argocd --set revision=some/branch | app_table | awk '{print $4}' | sort -u)
[ "$rev" = some/branch ] || fail "argocd apps: revision=some/branch rendered targetRevision '$rev'"

# deploy/argocd/root.yaml: the root Application that local-up.sh applies.
root=$(app_table <deploy/argocd/root.yaml)
grep -qxF "root argocd $repo main deploy/argocd/apps - argocd - true true false" <<<"$root" ||
  fail "argocd root: unexpected root Application: $root"
# local-up.sh overrides the revision: the root's targetRevision and the apps chart's value.
grep -qxF '          value: main' deploy/argocd/root.yaml ||
  fail "argocd root: no helm parameter revision=main"

# The GCP overlay (ADR 0011): an extra value file per service, the Cloud SQL instance as a helm
# parameter, and the policies of deploy/gcp.
gcpout=$(helm template apps "$apps" --namespace argocd --set valuesOverlay=deploy/gcp/values \
  --set policiesPath=deploy/gcp/policies --set cloudSqlInstance=p:r:i)
kubeconform -strict -summary -skip Application <<<"$gcpout"
gcptable=$(app_table <<<"$gcpout")
for svc in $services; do
  grep -qxF "svc-$svc argocd $repo main charts/service $svc shop ../../deploy/local/values/$svc.yaml,../../deploy/gcp/values/$svc.yaml true true false" <<<"$gcptable" ||
    fail "argocd apps: svc-$svc lacks the GCP overlay value file in:"$'\n'"$gcptable"
done
grep -qxF "policies argocd $repo main deploy/gcp/policies - - - true true false" <<<"$gcptable" ||
  fail "argocd apps: policies does not point at deploy/gcp/policies in:"$'\n'"$gcptable"
[ "$(grep -cF 'ignoreMissingValueFiles: true' <<<"$gcpout")" -eq 5 ] ||
  fail "argocd apps: expected ignoreMissingValueFiles on the five services"
[ "$(grep -cF -- '- name: cloudSqlProxy.instance' <<<"$gcpout")" -eq 5 ] ||
  fail "argocd apps: cloudSqlProxy.instance parameter missing"
grep -qF 'value: "p:r:i"' <<<"$gcpout" || fail "argocd apps: cloudSqlInstance value not passed"
# Without the overlay nothing of this is rendered.
for s in ignoreMissingValueFiles cloudSqlProxy deploy/gcp; do
  if grep -qF -- "$s" <<<"$out"; then fail "argocd apps: '$s' rendered with the default values"; fi
done

# deploy/gcp/root.yaml: placeholders that gcp-up.sh replaces with sed.
groot=deploy/gcp/root.yaml
grep -qxF "root argocd $repo REVISION deploy/argocd/apps - argocd - true true false" <<<"$(app_table <$groot)" ||
  fail "gcp root: unexpected root Application"
for s in '          value: REVISION' '    targetRevision: REVISION' '          value: deploy/gcp/values' \
  '          value: deploy/gcp/policies' '          value: CLOUDSQL_INSTANCE'; do
  grep -qxF -- "$s" $groot || fail "gcp root: lacks '$s'"
done

# deploy/gcp/policies and deploy/gcp/gateway (ADR 0011): the local policies plus the GCP changes.
echo "== gcp policies and gateway"
pol=$(kubectl kustomize deploy/gcp/policies) || fail "kubectl kustomize deploy/gcp/policies failed"
# No CRD schemas offline for the Gateway API and HealthCheckPolicy kinds.
kubeconform -strict -summary -skip Gateway,HTTPRoute,HealthCheckPolicy <<<"$pol"
kubeconform -strict -summary -skip Gateway,HTTPRoute,HealthCheckPolicy \
  deploy/gcp/gateway/gateway.yaml deploy/gcp/gateway/healthcheckpolicy.yaml deploy/local/gateway/httproute.yaml
# Every local policy stays, except egress-postgres, which egress-cloudsql replaces.
want=$({ ruby -ryaml -e 'ARGV.each { |f| YAML.load_stream(File.read(f)).each { |d| puts "#{d["metadata"]["namespace"]}/#{d["metadata"]["name"]}" if d } }' \
  deploy/local/policies/{shop,platform,observability,argocd,keda}.yaml |
  grep -vxF shop/egress-postgres; echo shop/egress-cloudsql; } | sort)
got=$(ruby -ryaml -e 'YAML.load_stream($stdin.read).each { |d| puts "#{d["metadata"]["namespace"]}/#{d["metadata"]["name"]}" if d }' <<<"$pol" | sort)
[ "$want" = "$got" ] || fail "gcp policies: names differ from the local ones:"$'\n'"$(diff <(echo "$want") <(echo "$got"))"
ruby -ryaml -e '
  docs = YAML.load_stream($stdin.read).select { |d| d }
  pol = ->(n) { docs.find { |d| d["metadata"]["name"] == n } }
  from = pol.("orders-ingress")["spec"]["ingress"][0]["from"]
  cidrs = from.map { |f| f["ipBlock"] && f["ipBlock"]["cidr"] }.compact
  abort "orders-ingress ipBlocks: #{cidrs}" unless cidrs.sort == %w[130.211.0.0/22 35.191.0.0/16]
  abort "orders-ingress lost its pod peers" unless from.size == 4
  e = pol.("egress-cloudsql")["spec"]["egress"]
  dest = e.flat_map { |r| r["ports"].map { |p| [r["to"][0]["ipBlock"]["cidr"], p["protocol"], p["port"]] } }.sort_by(&:to_s)
  exp = [["0.0.0.0/0", "TCP", 3307], ["0.0.0.0/0", "TCP", 443],
         ["169.254.169.252/32", "TCP", 988], ["169.254.169.254/32", "TCP", 80]].sort_by(&:to_s)
  abort "egress-cloudsql destinations: #{dest}" unless dest == exp
  abort "egress-cloudsql lacks the RFC 1918 exceptions" unless e[0]["to"][0]["ipBlock"]["except"] == %w[10.0.0.0/8 172.16.0.0/12 192.168.0.0/16]
' <<<"$pol" || fail "gcp policies: orders-ingress or egress-cloudsql content is wrong"
grep -qxF '  gatewayClassName: gke-l7-global-external-managed' deploy/gcp/gateway/gateway.yaml ||
  fail "gcp gateway: wrong gatewayClassName"
grep -qxF '        requestPath: /healthz' deploy/gcp/gateway/healthcheckpolicy.yaml ||
  fail "gcp gateway: health check path is not /healthz"

echo "CHART OK"
