# shellcheck shell=bash
# Bootstrap functions shared by scripts/local-up.sh (kind) and scripts/gcp-up.sh (GKE). The caller
# sources deploy/local/versions.env and sets:
#   CTX             the kube context every kubectl and helm call uses;
#   K               the kubectl command with that context, e.g. K=(kubectl --context "$CTX");
#   SERVICES        the five services (wait_apps counts their Applications);
#   VALUES_OVERLAY  optional: when deploy/<overlay>/values/<chart>.yaml exists, it is passed to
#                   helm as a second -f after deploy/local/values/<chart>.yaml (gcp on GKE);
#   INSTALL_METRICS_SERVER  optional, default true (GKE ships its own metrics-server);
#   APPS_TIMEOUT    optional, seconds wait_apps waits, default 300.

# Sets VALUES to the -f arguments for chart $1: the local values, then the overlay if it has one.
values_args() {
  VALUES=(-f "deploy/local/values/$1.yaml")
  if [ -n "${VALUES_OVERLAY:-}" ] && [ -f "deploy/$VALUES_OVERLAY/values/$1.yaml" ]; then
    VALUES+=(-f "deploy/$VALUES_OVERLAY/values/$1.yaml")
  fi
}

# Creates Secret grafana-admin (keys admin-user, admin-password) in observability, only if it is
# absent; never prints the password.
ensure_grafana_secret() {
  echo "==> ensuring grafana-admin secret"
  "${K[@]}" -n observability get secret grafana-admin >/dev/null 2>&1 && return
  "${K[@]}" -n observability create secret generic grafana-admin \
    --from-literal=admin-user=admin --from-literal=admin-password="$(openssl rand -hex 16)" >/dev/null
}

# The NATS PodMonitor needs the Prometheus Operator CRDs, which kube-prometheus-stack installs
# after the platform. Until they exist NATS is installed without it, and install_observability
# installs NATS again once they do.
install_nats() {
  local podmonitor=false
  "${K[@]}" get crd podmonitors.monitoring.coreos.com >/dev/null 2>&1 && podmonitor=true
  echo "==> installing nats chart $NATS_CHART_VERSION (PodMonitor: $podmonitor)"
  values_args nats
  helm repo add nats https://nats-io.github.io/k8s/helm/charts/ --force-update >/dev/null
  helm upgrade --install nats nats/nats --version "$NATS_CHART_VERSION" \
    --kube-context "$CTX" -n platform "${VALUES[@]}" \
    --set promExporter.podMonitor.enabled="$podmonitor"
}

install_mailpit() {
  echo "==> installing mailpit"
  "${K[@]}" apply -f deploy/local/platform/mailpit.yaml
}

# Runs before the services are installed, so their first spans and metrics have somewhere to go.
# The namespace itself comes from the namespaces step (ensure_grafana_secret needs it earlier).
install_observability() {
  if [ "${INSTALL_METRICS_SERVER:-true}" = true ]; then
    echo "==> installing metrics-server chart $METRICS_SERVER_CHART_VERSION"
    values_args metrics-server
    helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ --force-update >/dev/null
    helm upgrade --install metrics-server metrics-server/metrics-server \
      --version "$METRICS_SERVER_CHART_VERSION" --kube-context "$CTX" -n kube-system \
      "${VALUES[@]}"
  fi
  echo "==> installing kube-prometheus-stack chart $KUBE_PROMETHEUS_STACK_VERSION"
  values_args kube-prometheus-stack
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update >/dev/null
  helm upgrade --install kps prometheus-community/kube-prometheus-stack \
    --version "$KUBE_PROMETHEUS_STACK_VERSION" --kube-context "$CTX" -n observability \
    "${VALUES[@]}"
  if ! "${K[@]}" -n platform get podmonitor nats >/dev/null 2>&1; then
    install_nats
  fi
  echo "==> installing tempo chart $TEMPO_CHART_VERSION"
  values_args tempo
  helm repo add grafana-community https://grafana-community.github.io/helm-charts --force-update >/dev/null
  helm upgrade --install tempo grafana-community/tempo --version "$TEMPO_CHART_VERSION" \
    --kube-context "$CTX" -n observability "${VALUES[@]}"
  echo "==> installing loki chart $LOKI_CHART_VERSION"
  values_args loki
  helm upgrade --install loki grafana-community/loki --version "$LOKI_CHART_VERSION" \
    --kube-context "$CTX" -n observability "${VALUES[@]}"
  echo "==> installing opentelemetry-collector chart $OTEL_COLLECTOR_CHART_VERSION"
  values_args otel-collector
  helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts --force-update >/dev/null
  helm upgrade --install otel-collector open-telemetry/opentelemetry-collector \
    --version "$OTEL_COLLECTOR_CHART_VERSION" --kube-context "$CTX" -n observability \
    "${VALUES[@]}"

  echo "==> waiting for the observability stack"
  if [ "${INSTALL_METRICS_SERVER:-true}" = true ]; then
    "${K[@]}" -n kube-system rollout status deployment/metrics-server --timeout=180s
  fi
  local d
  for d in kps-operator kps-kube-state-metrics kps-grafana otel-collector; do
    "${K[@]}" -n observability rollout status "deployment/$d" --timeout=300s
  done
  "${K[@]}" -n observability rollout status statefulset/tempo --timeout=180s
  "${K[@]}" -n observability rollout status statefulset/loki --timeout=180s
  # The operator creates these StatefulSets asynchronously; wait on the custom resources instead.
  "${K[@]}" -n observability wait --for=condition=Available prometheus/kps-prometheus --timeout=300s
  "${K[@]}" -n observability wait --for=condition=Available alertmanager/kps-alertmanager --timeout=300s
  "${K[@]}" -n platform rollout status statefulset/nats --timeout=180s
  # charts/saga-observability (dashboard, SLO, alerts) is Argo CD's; it needs the PrometheusRule
  # CRD installed above.
}

# KEDA (ADR 0012) is bootstrap like Argo CD: its ScaledObject CRD must exist before Argo CD syncs
# svc-payments, whose chart renders a ScaledObject. --wait returns once its three Deployments
# (operator, metrics API server, admission webhooks) are ready.
install_keda() {
  echo "==> installing keda chart $KEDA_CHART_VERSION"
  values_args keda
  helm repo add kedacore https://kedacore.github.io/charts --force-update >/dev/null
  helm upgrade --install keda kedacore/keda --version "$KEDA_CHART_VERSION" \
    --kube-context "$CTX" -n keda "${VALUES[@]}" --wait
}

# Argo CD itself is bootstrap, installed here with Helm; the workload is Argo CD's (ADR 0010).
# Its UI is reached with make argocd (port-forward); the Service stays ClusterIP.
install_argocd() {
  echo "==> installing argo-cd chart $ARGOCD_CHART_VERSION"
  values_args argo-cd
  helm repo add argo https://argoproj.github.io/argo-helm --force-update >/dev/null
  helm upgrade --install argocd argo/argo-cd --version "$ARGOCD_CHART_VERSION" \
    --kube-context "$CTX" -n argocd "${VALUES[@]}"
  local d
  for d in argocd-redis argocd-repo-server argocd-server; do
    "${K[@]}" -n argocd rollout status "deployment/$d" --timeout=180s
  done
  "${K[@]}" -n argocd rollout status statefulset/argocd-application-controller --timeout=180s
}

# Waits until root and the Applications it renders are all Synced and Healthy. A service opens its
# HTTP port only after Postgres and NATS answer, and its startup probe gives it up to 2 minutes.
wait_apps() {
  echo "==> waiting for the Argo CD Applications (Synced and Healthy)"
  local timeout=${APPS_TIMEOUT:-300}
  local want=$((1 + ${#SERVICES[@]} + 2)) deadline=$((SECONDS + timeout)) status ok=0
  while :; do
    status=$("${K[@]}" -n argocd get applications.argoproj.io \
      -o jsonpath='{range .items[*]}{.metadata.name} {.status.sync.status} {.status.health.status}{"\n"}{end}')
    # Three polls in a row: right after a sync an Application can read Synced before the
    # controller has compared it again.
    if [ "$(grep -c ' Synced Healthy$' <<<"$status")" -eq "$want" ] &&
      [ "$(grep -c . <<<"$status")" -eq "$want" ]; then
      ok=$((ok + 1))
    else
      ok=0
    fi
    if [ "$ok" -ge 3 ]; then
      echo "    $want Applications Synced and Healthy"
      return
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "Applications not Synced and Healthy after $timeout s:" >&2
      echo "$status" >&2
      exit 1
    fi
    sleep 5
  done
}
