#!/usr/bin/env bash
# Runnable end-to-end Kubernetes demo & validation for the core-upg-vpp
# VPP/DPDK 5G UPF HPA stack.
#
# Deploys the actual core-upg-vpp/manifests/hpa-sriov/ Prometheus scrape
# config, upf-scaling-rules.yaml (60% scale-out / 1% C0 scale-in),
# prometheus-adapter-rules.yaml, and upf-hpa.yaml, together with pods
# executing core-upg-vpp/scripts/k8s-lifecycle/ (upf_entrypoint.sh,
# upf_k8s_vpp_conf.sh, upf_ready.sh, upf_ctl_api.py, upf_prestop_drain.sh).
#
# Usage:
#   ./demo.sh setup      create kind cluster (unless KUBE_CONTEXT is set),
#                        build/load image, install Prometheus + Adapter + UPF
#   ./demo.sh run        execute idle -> hotspot (>60% scale-out) ->
#                        spread (hold) -> drop (<1% C0 scale-in + drain)
#   ./demo.sh all        setup + run (default)
#   ./demo.sh teardown   remove workloads (and kind cluster if created)
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../../.." && pwd)
PROD_HPA="$REPO_ROOT/core-upg-vpp/manifests/hpa-sriov"

CMD=${1:-all}
CLUSTER=${CLUSTER:-upf-hpa-demo}
if [[ -n "${KUBE_CONTEXT:-}" ]]; then
  MODE=existing
  CTX=$KUBE_CONTEXT
else
  MODE=kind
  CTX="kind-$CLUSTER"
fi

NS=upf
MON_NS=${MON_NS:-monitoring}
IMAGE=${IMAGE:-core-upg-vpp/upf-hpa-demo:dev}
MAX_REPLICAS=${MAX_REPLICAS:-4}
SCALE_UP_WINDOW=${SCALE_UP_WINDOW:-15}
SCALE_UP_PERIOD=${SCALE_UP_PERIOD:-30}
SCALE_DOWN_WINDOW=${SCALE_DOWN_WINDOW:-60}
SCALE_DOWN_PERIOD=${SCALE_DOWN_PERIOD:-30}
PROM_CHART_VERSION=${PROM_CHART_VERSION:-27.31.0}
ADAPTER_CHART_VERSION=${ADAPTER_CHART_VERSION:-4.14.2}

k() { kubectl --context "$CTX" "$@"; }
ts() { date -u '+%H:%M:%SZ'; }
banner() { printf '\n==================== %s [%s] ====================\n' "$*" "$(ts)"; }
say() { printf '[%s] %s\n' "$(ts)" "$*"; }
die() { say "ERROR: $*"; exit 1; }

wait_until() {
  local timeout=$1 interval=$2 desc=$3; shift 3
  local start=$SECONDS
  until "$@"; do
    if (( SECONDS - start >= timeout )); then
      die "TIMEOUT (${timeout}s) waiting for: $desc"
    fi
    sleep "$interval"
  done
  say "OK: $desc ($((SECONDS - start))s)"
}

prom_query() {
  local expr=$1
  k -n "$MON_NS" exec deploy/prometheus-server -- \
    wget -qO- --post-data="query=$(python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1]))' "$expr")" \
    http://127.0.0.1:9090/api/v1/query 2>/dev/null \
    | python3 -c 'import json,sys; d=json.load(sys.stdin)["data"]["result"]; print(d[0]["value"][1] if d else "NaN")'
}

sim_post() {
  local payload=$1
  k -n "$NS" exec deploy/smf-gnb-sim -- \
    curl -fsS -X POST -H 'Content-Type: application/json' -d "$payload" http://127.0.0.1:8090/load
}

sim_stats() {
  k -n "$NS" exec deploy/smf-gnb-sim -- curl -fsS http://127.0.0.1:8090/stats
}

hpa_replicas() {
  k -n "$NS" get deploy upf-hpa -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0
}

hpa_desired() {
  k -n "$NS" get hpa upf-hpa -o jsonpath='{.status.desiredReplicas}' 2>/dev/null || echo 0
}

print_status() {
  local max_pod c0_max sig ready_r desired_r
  max_pod=$(prom_query 'upf:cpu_util_max_pod:percent{namespace="upf",app="upf-hpa"}')
  c0_max=$(prom_query 'upf:c0_max_all_vcpus:percent{namespace="upf",app="upf-hpa"}')
  sig=$(prom_query 'upf:scaling_signal{namespace="upf",app="upf-hpa"}')
  ready_r=$(hpa_replicas)
  desired_r=$(hpa_desired)
  say "metrics: cpu_util_max_pod=${max_pod}% c0_max_all_vcpus=${c0_max}% scaling_signal=${sig} replicas(ready/desired)=${ready_r}/${desired_r}"
}

do_setup() {
  banner "Setup: cluster, image, Prometheus, Adapter, core-upg-vpp UPF"

  if [[ "$MODE" == "kind" ]]; then
    if command -v iptables-legacy >/dev/null 2>&1; then
      sudo iptables-legacy -P FORWARD ACCEPT 2>/dev/null || true
    fi
    if ! kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
      say "Creating kind cluster '$CLUSTER'"
      kind create cluster --name "$CLUSTER" --config "$SCRIPT_DIR/kind-cluster.yaml" --wait 120s
    else
      say "Reusing existing kind cluster '$CLUSTER'"
    fi
  fi

  say "Building UPF HPA demo image ($IMAGE) from core-upg-vpp/scripts/k8s-lifecycle/"
  docker build -t "$IMAGE" -f "$SCRIPT_DIR/Dockerfile" "$REPO_ROOT"

  if [[ "$MODE" == "kind" ]]; then
    say "Loading $IMAGE into kind cluster '$CLUSTER'"
    kind load docker-image "$IMAGE" --name "$CLUSTER"
  fi

  say "Installing Prometheus with production core-upg-vpp scrape config + upf-scaling-rules.yaml"
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
  helm repo update prometheus-community >/dev/null
  k create namespace "$MON_NS" --dry-run=client -o yaml | k apply -f -

  helm --kube-context "$CTX" upgrade --install prometheus prometheus-community/prometheus \
    -n "$MON_NS" \
    -f "$PROD_HPA/metrics/prometheus-scrape-config.yaml" \
    -f "$PROD_HPA/metrics/upf-scaling-rules.yaml" \
    --set server.global.scrape_interval=5s \
    --set server.global.scrape_timeout=4s \
    --set server.global.evaluation_interval=5s \
    --set server.persistentVolume.enabled=false \
    --set alertmanager.enabled=false \
    --set kube-state-metrics.enabled=false \
    --set prometheus-node-exporter.enabled=false \
    --set prometheus-pushgateway.enabled=false \
    --wait --timeout 180s

  say "Installing Prometheus Adapter with production core-upg-vpp prometheus-adapter-rules.yaml"
  helm --kube-context "$CTX" upgrade --install prometheus-adapter prometheus-community/prometheus-adapter \
    -n "$MON_NS" \
    -f "$PROD_HPA/metrics/prometheus-adapter-rules.yaml" \
    --set prometheus.url="http://prometheus-server.${MON_NS}.svc" \
    --set metricsRelistInterval=10s \
    --wait --timeout 180s

  say "Deploying core-upg-vpp UPF Deployment + Service + RBAC + smf-gnb-sim"
  k -n "$NS" delete hpa upf-hpa --ignore-not-found >/dev/null 2>&1 || true
  sed "s#core-upg-vpp/upf-hpa-demo:dev#${IMAGE}#g" "$SCRIPT_DIR/manifests/upf-hpa-demo-deployment.yaml" | k apply -f -
  sed "s#core-upg-vpp/upf-hpa-demo:dev#${IMAGE}#g" "$SCRIPT_DIR/manifests/smf-gnb-sim.yaml" | k apply -f -

  k -n "$NS" rollout restart deploy/upf-hpa deploy/smf-gnb-sim >/dev/null 2>&1 || true
  k -n "$NS" rollout status deploy/upf-hpa --timeout=120s
  k -n "$NS" rollout status deploy/smf-gnb-sim --timeout=120s

  wait_until 120 5 "external.metrics.k8s.io/v1beta1 upf_scaling_signal available" bash -c \
    "kubectl --context '$CTX' get --raw '/apis/external.metrics.k8s.io/v1beta1/namespaces/upf/upf_scaling_signal?labelSelector=app%3Dupf-hpa' 2>/dev/null | grep -q upf_scaling_signal"

  say "Applying production HorizontalPodAutoscaler (upf-hpa.yaml) with demo windows (max=${MAX_REPLICAS}, scaleUp=${SCALE_UP_WINDOW}s/+1/${SCALE_UP_PERIOD}s, scaleDown=${SCALE_DOWN_WINDOW}s/-1/${SCALE_DOWN_PERIOD}s)"
  sed -e "s/maxReplicas: 14/maxReplicas: ${MAX_REPLICAS}/" \
      -e "s/stabilizationWindowSeconds: 60/stabilizationWindowSeconds: ${SCALE_UP_WINDOW}/" \
      -e "s/periodSeconds: 60/periodSeconds: ${SCALE_UP_PERIOD}/" \
      -e "s/stabilizationWindowSeconds: 300/stabilizationWindowSeconds: ${SCALE_DOWN_WINDOW}/" \
      -e "s/periodSeconds: 300/periodSeconds: ${SCALE_DOWN_PERIOD}/" \
      "$PROD_HPA/upf-hpa.yaml" | k apply -f -
}

do_run() {
  local drain_log_dir
  drain_log_dir=$(mktemp -d)
  trap "rm -rf '$drain_log_dir'" EXIT

  banner "Phase 1: Verify UPF readiness gating, N3 tap tc mirred, VPP interfaces & external metric"
  local pod0
  pod0=$(k -n "$NS" get pods -l app=upf-hpa -o json | jq -r '[.items[] | select(.metadata.deletionTimestamp == null and (.status.conditions[]? | select(.type=="Ready" and .status=="True")))][0].metadata.name')
  say "Inspecting pod $pod0:"
  k -n "$NS" exec "$pod0" -c upf-dp -- /5gupf/scripts/k8s-lifecycle/upf_ready.sh
  k -n "$NS" exec "$pod0" -c upf-dp -- vppctl -s /run/vpp/cli.sock show hardware-interfaces brief
  k -n "$NS" exec "$pod0" -c upf-dp -- sh -c '
    mode=$(cat /run/vpp/n3_wired)
    echo "N3 L2 wiring mode: $mode"
    if [ "$mode" = "bridge" ]; then
      ip link show master br-n3
    else
      tc filter show dev n3-net ingress
      tc filter show dev vpp-n3 ingress
    fi
  '
  say "External metric API response:"
  k get --raw '/apis/external.metrics.k8s.io/v1beta1/namespaces/upf/upf_scaling_signal?labelSelector=app%3Dupf-hpa' | jq .

  banner "Phase 2: Idle (C0 < 1% across all vCPUs -> signal=0, HPA holds minReplicas=2)"
  sim_post '{"mode":"idle","sessions":0,"pps_per_session":0}' >/dev/null
  wait_until 90 5 "idle signal == 0 and readyReplicas == 2" bash -c '
    sig=$('"$0"' _prom "upf:scaling_signal{namespace=\"upf\",app=\"upf-hpa\"}")
    r=$(kubectl --context "'"$CTX"'" -n upf get deploy upf-hpa -o jsonpath="{.status.readyReplicas}")
    [[ "$sig" == "0" && "$r" == "2" ]]
  '
  print_status

  banner "Phase 3: Hotspot (pin load to 1 pod > 60% CPU while other idles -> scale out 2 -> ${MAX_REPLICAS})"
  sim_post '{"mode":"hotspot","sessions":40,"pps_per_session":38}' >/dev/null
  wait_until 90 5 "cpu_util_max_pod > 60% and scaling_signal >= 1.15" bash -c '
    v=$('"$0"' _prom "upf:cpu_util_max_pod:percent{namespace=\"upf\",app=\"upf-hpa\"}")
    s=$('"$0"' _prom "upf:scaling_signal{namespace=\"upf\",app=\"upf-hpa\"}")
    python3 -c "import sys; v=float(sys.argv[1]); s=float(sys.argv[2]); sys.exit(0 if v > 60.0 and s >= 1.15 else 1)" "$v" "$s" 2>/dev/null
  '
  print_status
  say "Per-pod CPU utilisation during hotspot (proving single hot pod > 60% triggers scale-out even when average < 60%):"
  k -n "$MON_NS" exec deploy/prometheus-server -- \
    wget -qO- 'http://127.0.0.1:9090/api/v1/query?query=upf:pod_cpu_util:percent{namespace="upf",app="upf-hpa"}' \
    | python3 -c 'import json,sys
for r in json.load(sys.stdin)["data"]["result"]:
    print("  %s: %.2f%%" % (r["metric"]["pod"], float(r["value"][1])))'

  wait_until 240 5 "HPA scales out to ${MAX_REPLICAS} Ready replicas" bash -c '
    r=$(kubectl --context "'"$CTX"'" -n upf get deploy upf-hpa -o jsonpath="{.status.readyReplicas}")
    [[ "$r" == "'"$MAX_REPLICAS"'" ]]
  '
  print_status

  banner "Phase 4: Spread (1% - 60% hold band -> signal=1, HPA holds at ${MAX_REPLICAS})"
  sim_post '{"mode":"spread","sessions":40,"pps_per_session":15}' >/dev/null
  wait_until 120 5 "scaling_signal == 1 in hold band" bash -c '
    s=$('"$0"' _prom "upf:scaling_signal{namespace=\"upf\",app=\"upf-hpa\"}")
    [[ "$s" == "1" ]]
  '
  sleep 20
  print_status
  [[ "$(hpa_replicas)" == "$MAX_REPLICAS" ]] || die "Expected replicas to hold at $MAX_REPLICAS in hold band"

  banner "Phase 5: Drop (all vCPUs < 1% C0 -> signal=0 -> scale in ${MAX_REPLICAS} -> 2 with graceful preStop drain)"
  # Stream logs of all current pods in background so we capture preStop drain logs of victims before deletion
  local p
  for p in $(k -n "$NS" get pods -l app=upf-hpa -o jsonpath='{.items[*].metadata.name}'); do
    k -n "$NS" logs -f "$p" -c upf-dp > "$drain_log_dir/${p}.log" 2>&1 &
  done

  sim_post '{"mode":"drop","sessions":4,"pps_per_session":1}' >/dev/null
  wait_until 120 5 "c0_max_all_vcpus < 1% and scaling_signal == 0" bash -c '
    c=$('"$0"' _prom "upf:c0_max_all_vcpus:percent{namespace=\"upf\",app=\"upf-hpa\"}")
    s=$('"$0"' _prom "upf:scaling_signal{namespace=\"upf\",app=\"upf-hpa\"}")
    python3 -c "import sys; c=float(sys.argv[1]); s=float(sys.argv[2]); sys.exit(0 if c < 1.0 and s == 0.0 else 1)" "$c" "$s" 2>/dev/null
  '
  print_status

  wait_until 240 5 "HPA scales in to minReplicas=2" bash -c '
    r=$(kubectl --context "'"$CTX"'" -n upf get deploy upf-hpa -o jsonpath="{.status.readyReplicas}")
    d=$(kubectl --context "'"$CTX"'" -n upf get hpa upf-hpa -o jsonpath="{.status.desiredReplicas}")
    [[ "$r" == "2" && "$d" == "2" ]]
  '
  print_status
  sleep 3

  banner "Verification: Drain logs, HPA events, and zero-loss traffic summary"
  local drained_count=0
  for f in "$drain_log_dir"/*.log; do
    if grep -q "DRAIN: entering drain mode" "$f"; then
      drained_count=$((drained_count + 1))
      say "Victim pod $(basename "$f" .log) drain log:"
      grep -E "DRAIN:|SIGTERM:" "$f" | sed 's/^/  /'
    fi
  done
  (( drained_count >= 1 )) || die "Expected at least 1 pod to show graceful DRAIN logs"

  say "HPA events:"
  k -n "$NS" describe hpa upf-hpa | sed -n '/Events:/,$p'

  say "SMF/gNB simulator stats:"
  local stats
  stats=$(sim_stats)
  echo "$stats" | jq .
  local lost
  lost=$(echo "$stats" | jq -r '.packets_lost')
  [[ "$lost" == "0" ]] || die "Expected 0 lost packets during scale-out and drain, got $lost"

  banner "PASS: core-upg-vpp VPP UPF HPA end-to-end live run succeeded"
}

do_teardown() {
  banner "Teardown"
  if [[ "$MODE" == "kind" ]]; then
    kind delete cluster --name "$CLUSTER" || true
  else
    k delete -f "$PROD_HPA/upf-hpa.yaml" --ignore-not-found || true
    k delete -f "$SCRIPT_DIR/manifests/smf-gnb-sim.yaml" --ignore-not-found || true
    k delete -f "$SCRIPT_DIR/manifests/upf-hpa-demo-deployment.yaml" --ignore-not-found || true
  fi
}

case "$CMD" in
  _prom) prom_query "$2" ;;
  setup) do_setup ;;
  run) do_run ;;
  all) do_setup; do_run ;;
  teardown) do_teardown ;;
  *) echo "Usage: $0 [setup|run|all|teardown]" >&2; exit 2 ;;
esac
