#!/usr/bin/env bash
# HPA for DPDK poll-mode apps: kind PoC.
#
#   ./demo.sh setup   kind cluster, images, metrics-server, Prometheus, Prometheus Adapter, VF pool
#   ./demo.sh part1   CPU-based HPA on real dpdk-testpmd: scales out at 0 PPS (anti-pattern)
#   ./demo.sh part2   custom-metric HPA: scale-out under load, drain-safe scale-in
#   ./demo.sh all     setup + part1 + part2 (default)
#
# Env: CLUSTER (hpa-dpdk), SCALE_DOWN_WINDOW (300), HIGH_SESSIONS (120),
#      LOW_SESSIONS (8), PPS_PER_SESSION (25), VF_POOL (4), LOG_DIR.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CLUSTER=${CLUSTER:-hpa-dpdk}
NS=hpa-poc
SCALE_DOWN_WINDOW=${SCALE_DOWN_WINDOW:-300}
HIGH_SESSIONS=${HIGH_SESSIONS:-120}
LOW_SESSIONS=${LOW_SESSIONS:-8}
PPS_PER_SESSION=${PPS_PER_SESSION:-25}
VF_POOL=${VF_POOL:-4}
PROM_CHART_VERSION=31.2.0
ADAPTER_CHART_VERSION=5.4.4
METRICS_SERVER_VERSION=v0.7.2
LOG_DIR=${LOG_DIR:-$ROOT/evidence/run-$(date -u +%Y%m%dT%H%M%SZ)}
mkdir -p "$LOG_DIR/pods"

exec > >(tee -a "$LOG_DIR/demo.log") 2>&1

k() { kubectl --context "kind-$CLUSTER" "$@"; }
ts() { date -u +%H:%M:%SZ; }
banner() { printf '\n==================== %s  [%s] ====================\n' "$*" "$(ts)"; }
say() { printf '[%s] %s\n' "$(ts)" "$*"; }

wait_until() { # wait_until <timeout_s> <interval_s> <description> <cmd...>
  local timeout=$1 interval=$2 desc=$3; shift 3
  local start=$SECONDS
  until "$@"; do
    if (( SECONDS - start >= timeout )); then say "TIMEOUT waiting for: $desc"; return 1; fi
    sleep "$interval"
  done
  say "OK: $desc ($((SECONDS - start))s)"
}

BG_PIDS=()
cleanup_bg() {
  for p in "${BG_PIDS[@]:-}"; do kill "$p" 2>/dev/null || true; done
  pkill -f "kubectl --context kind-$CLUSTER -n $NS logs -f" 2>/dev/null || true
}
trap cleanup_bg EXIT

# ---------------------------------------------------------------- setup
setup() {
  banner "SETUP"
  if ! kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
    kind create cluster --name "$CLUSTER" --config "$ROOT/kind-cluster.yaml"
  fi
  say "building images"
  docker build -q -t poc/hpa-dpdk-app:dev -f "$ROOT/images/app/Dockerfile" "$ROOT/app"
  docker build -q -t poc/testpmd:dev "$ROOT/images/testpmd"
  kind load docker-image --name "$CLUSTER" poc/hpa-dpdk-app:dev poc/testpmd:dev

  say "metrics-server (for the CPU HPA and kubectl top)"
  k apply -f "https://github.com/kubernetes-sigs/metrics-server/releases/download/${METRICS_SERVER_VERSION}/components.yaml"
  k -n kube-system patch deploy metrics-server --type=json \
    -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"},{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--metric-resolution=15s"}]' 2>/dev/null || true

  say "Prometheus + Prometheus Adapter"
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
  helm repo update prometheus-community >/dev/null
  helm upgrade --install prometheus prometheus-community/prometheus --version "$PROM_CHART_VERSION" \
    --kube-context "kind-$CLUSTER" -n monitoring --create-namespace -f "$ROOT/monitoring/prometheus-values.yaml" --wait
  helm upgrade --install prometheus-adapter prometheus-community/prometheus-adapter --version "$ADAPTER_CHART_VERSION" \
    --kube-context "kind-$CLUSTER" -n monitoring -f "$ROOT/monitoring/prometheus-adapter-values.yaml" --wait
  k -n kube-system rollout status deploy/metrics-server --timeout=180s

  # Emulated pre-provisioned SR-IOV VF pool: a finite extended resource.
  local node; node=$(k get nodes -o jsonpath='{.items[0].metadata.name}')
  k patch node "$node" --subresource=status --type=json \
    -p "[{\"op\":\"add\",\"path\":\"/status/capacity/poc.dpdk.io~1vf\",\"value\":\"$VF_POOL\"}]"
  wait_until 60 2 "node advertises the VF pool" \
    bash -c "[[ -n \"\$(kubectl --context kind-$CLUSTER get node $node -o jsonpath='{.status.allocatable.poc\.dpdk\.io/vf}')\" ]]"
  say "node $node VF pool: $(k get node "$node" -o jsonpath='{.status.allocatable.poc\.dpdk\.io/vf}') x poc.dpdk.io/vf"
  wait_until 180 5 "metrics.k8s.io and custom.metrics.k8s.io APIs available" \
    bash -c "kubectl --context kind-$CLUSTER get apiservice v1beta1.metrics.k8s.io v1beta1.custom.metrics.k8s.io -o jsonpath='{.items[*].status.conditions[0].status}' | grep -qv False"
  k apply -f "$ROOT/k8s/00-namespace.yaml"
}

# ---------------------------------------------------------------- part 1
hpa_replicas() { k -n "$NS" get hpa "$1" -o jsonpath='{.status.currentReplicas}' 2>/dev/null; }

mark() { echo "$1=$(date -u +%s)" >> "$LOG_DIR/summary.env"; }

part1() {
  banner "PART 1: CPU-based HPA on real DPDK testpmd (0 PPS)"
  mark t_part1_start
  k apply -f "$ROOT/k8s/00-namespace.yaml"
  k apply -f "$ROOT/k8s/cpu-hpa/testpmd-cpu-hpa.yaml"
  k -n "$NS" rollout status deploy/testpmd --timeout=180s
  say "testpmd is forwarding nothing (net_null with no-rx=1); its PMD lcore still spins:"
  local start=$SECONDS
  while (( SECONDS - start < 240 )); do
    echo "--- [$(ts)] t=$((SECONDS - start))s"
    k -n "$NS" get hpa testpmd-cpu --no-headers 2>/dev/null || true
    k -n "$NS" top pods -l app=testpmd --no-headers 2>/dev/null || true
    [[ "$(hpa_replicas testpmd-cpu)" == "4" ]] && \
      [[ "$(k -n "$NS" get deploy testpmd -o jsonpath='{.status.readyReplicas}')" == "4" ]] && break
    sleep 15
  done
  local pod; pod=$(k -n "$NS" get pods -l app=testpmd -o jsonpath='{.items[0].metadata.name}')
  say "testpmd port statistics from $pod (proves 0 packets/s):"
  sleep 31
  k -n "$NS" logs "$pod" | tr -d '\033' | grep -E "RX-packets|Rx-pps" | tail -2
  k -n "$NS" logs "$pod" > "$LOG_DIR/pods/testpmd-$pod.log" 2>&1 || true
  local reps; reps=$(hpa_replicas testpmd-cpu)
  echo
  say "PART 1 RESULT: CPU HPA scaled testpmd 1 -> ${reps} replicas while forwarding 0 PPS. CPU is not a load signal for poll-mode apps."
  echo "part1_replicas_at_idle=${reps}" >> "$LOG_DIR/summary.env"
  k -n "$NS" get events --field-selector involvedObject.kind=HorizontalPodAutoscaler,involvedObject.name=testpmd-cpu \
    -o custom-columns=TIME:.lastTimestamp,REASON:.reason,MESSAGE:.message > "$LOG_DIR/hpa-events-testpmd.txt" || true
  cat "$LOG_DIR/hpa-events-testpmd.txt"
  k delete -f "$ROOT/k8s/cpu-hpa/testpmd-cpu-hpa.yaml" --wait=true
  mark t_part1_end
}

# ---------------------------------------------------------------- part 2
follow_logs() { # stream every pmd-app/trafficgen pod's logs, including pods created later
  declare -A seen=()
  while true; do
    for p in $(k -n "$NS" get pods -l 'app in (pmd-app,trafficgen)' -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
      if [[ -z "${seen[$p]:-}" ]]; then
        if k -n "$NS" logs "$p" --tail=1 >/dev/null 2>&1; then
          seen[$p]=1
          k -n "$NS" logs -f "$p" > "$LOG_DIR/pods/$p.log" 2>&1 &
        fi
      fi
    done
    sleep 1
  done
}

hpa_timeline() {
  echo "time | replicas(current/desired) | targets(pps,sessions) | pods" > "$LOG_DIR/hpa-timeline.log"
  while true; do
    local line pods
    line=$(k -n "$NS" get hpa pmd-app -o jsonpath='{.status.currentReplicas}/{.status.desiredReplicas} | {range .status.currentMetrics[*]}{.pods.metric.name}={.pods.current.averageValue} {end}' 2>/dev/null || true)
    pods=$(k -n "$NS" get pods -l app=pmd-app --no-headers 2>/dev/null | awk '{printf "%s:%s:%s ", substr($1, length($1)-4), $2, $3}')
    echo "$(ts) | $line | $pods" >> "$LOG_DIR/hpa-timeline.log"
    sleep 5
  done
}

show_state() {
  echo "--- [$(ts)]"
  k -n "$NS" get hpa pmd-app --no-headers 2>/dev/null || true
  k -n "$NS" get pods -l app=pmd-app -o wide --no-headers 2>/dev/null | awk '{print "   ", $1, $2, $3, $6}'
  k -n "$NS" logs deploy/trafficgen --tail=1 2>/dev/null | sed 's/^/    tg: /' || true
}

pod_count() { k -n "$NS" get pods -l app=pmd-app --no-headers 2>/dev/null | wc -l; }
ready_count() { k -n "$NS" get deploy pmd-app -o jsonpath='{.status.readyReplicas}' 2>/dev/null; }
tg() { k -n "$NS" exec deploy/trafficgen -- /usr/local/bin/trafficgen "$@"; }

MAX_SEEN=1
track_max() { local r; r=$(hpa_replicas pmd-app); [[ -n "$r" ]] && (( r > MAX_SEEN )) && MAX_SEEN=$r; true; }

scaled_to() { track_max; [[ "$(hpa_replicas pmd-app)" == "$1" && "$(ready_count)" == "$1" ]]; }
fully_scaled_in() { track_max; show_state; [[ "$(pod_count)" == "1" && "$(hpa_replicas pmd-app)" == "1" ]]; }

part2() {
  banner "PART 2: custom-metric HPA (PPS + active sessions via Prometheus Adapter)"
  mark t_part2_start
  k apply -f "$ROOT/k8s/00-namespace.yaml"
  k apply -f "$ROOT/k8s/pmd-app/pmd-app.yaml" -f "$ROOT/k8s/trafficgen/trafficgen.yaml"
  if [[ "$SCALE_DOWN_WINDOW" != "300" ]]; then
    k -n "$NS" patch hpa pmd-app --type=merge -p "{\"spec\":{\"behavior\":{\"scaleDown\":{\"stabilizationWindowSeconds\":$SCALE_DOWN_WINDOW}}}}"
  fi
  say "HPA scaleDown.stabilizationWindowSeconds=$(k -n "$NS" get hpa pmd-app -o jsonpath='{.spec.behavior.scaleDown.stabilizationWindowSeconds}')"
  follow_logs & BG_PIDS+=($!)
  hpa_timeline & BG_PIDS+=($!)
  k -n "$NS" rollout status deploy/trafficgen --timeout=180s
  k -n "$NS" rollout status deploy/pmd-app --timeout=180s

  banner "2a. readiness gating (EAL -> VF bind -> mempool -> workers)"
  local p0; p0=$(k -n "$NS" get pods -l app=pmd-app -o jsonpath='{.items[0].metadata.name}')
  k -n "$NS" logs "$p0" | grep -E "INIT|READY"
  say "pod started=$(k -n "$NS" get pod "$p0" -o jsonpath='{.status.startTime}') Ready=$(k -n "$NS" get pod "$p0" -o jsonpath='{.status.conditions[?(@.type=="Ready")].lastTransitionTime}')"

  banner "2b. idle: PMD burns its full CPU at 0 PPS, custom-metric HPA stays at 1"
  wait_until 180 5 "custom metrics API serving pmd_rx_packets_per_second" \
    bash -c "kubectl --context kind-$CLUSTER get --raw '/apis/custom.metrics.k8s.io/v1beta1/namespaces/$NS/pods/*/pmd_rx_packets_per_second' 2>/dev/null | grep -q '\"value\"'"
  wait_until 180 5 "HPA has metric values" bash -c "kubectl --context kind-$CLUSTER -n $NS get hpa pmd-app -o jsonpath='{.status.currentMetrics[0].pods.current.averageValue}' | grep -q ."
  sleep 20
  k -n "$NS" top pods -l app=pmd-app || true
  k -n "$NS" get hpa pmd-app
  k get --raw "/apis/custom.metrics.k8s.io/v1beta1/namespaces/$NS/pods/*/pmd_rx_packets_per_second" | jq -c '.items[] | {pod: .describedObject.name, pps: .value}'
  say "=> CPU ~= limit (would trigger a CPU HPA), but PPS=0 and sessions=0 so replicas stay at $(hpa_replicas pmd-app)."
  echo "part2_idle_replicas=$(hpa_replicas pmd-app)" >> "$LOG_DIR/summary.env"

  banner "2c. load ON: ${HIGH_SESSIONS} sessions x ${PPS_PER_SESSION} pps"
  mark t_load_on
  tg load --sessions "$HIGH_SESSIONS" --pps "$PPS_PER_SESSION"
  local start=$SECONDS
  until scaled_to "$VF_POOL"; do
    show_state
    (( SECONDS - start > 360 )) && { say "did not reach $VF_POOL replicas"; break; }
    sleep 10
  done
  show_state
  say "scale-out took $((SECONDS - start))s; new pods received NEW sessions only after /readyz=200"
  say "holding load 60s"
  sleep 60
  show_state
  tg stats | jq -c '.backends[] | {pod, ready, active, sessions, lost}'

  banner "2d. load DROP: ${LOW_SESSIONS} sessions (existing sessions finish naturally)"
  mark t_load_drop
  tg load --sessions "$LOW_SESSIONS"
  say "expect: HPA waits ${SCALE_DOWN_WINDOW}s (stabilization), then removes 1 pod / 30s; each victim drains before exit"
  start=$SECONDS
  until fully_scaled_in; do
    (( SECONDS - start > SCALE_DOWN_WINDOW + 600 )) && { say "scale-in did not complete"; break; }
    sleep 15
  done
  say "scale-in finished $((SECONDS - start))s after load drop"
  sleep 10
  collect_evidence
}

prom_query() {
  k get --raw "/api/v1/namespaces/monitoring/services/prometheus-server:80/proxy/api/v1/query?query=$(jq -rn --arg q "$1" '$q|@uri')" \
    | jq -r '.data.result[] | "\(.metric.pod // "-") \(.value[1])"'
}

export_series() { # Prometheus range queries -> $LOG_DIR/prom/*.json (input for tools/plot_evidence.py)
  local start end; start=$(grep -m1 -E '^t_part(1|2)_start=' "$LOG_DIR/summary.env" | cut -d= -f2); end=$(date -u +%s)
  mkdir -p "$LOG_DIR/prom"
  local -A q=(
    [cpu]='sum by (pod) (rate(container_cpu_usage_seconds_total{namespace="hpa-poc",container=~"pmd|testpmd"}[1m]))'
    [pps]='sum by (pod) (rate(pmd_rx_packets_total{namespace="hpa-poc"}[30s]))'
    [sessions]='sum by (pod) (pmd_active_sessions{namespace="hpa-poc"})'
    [pods_ready]='sum(pmd_ready{namespace="hpa-poc"})'
    [pods_testpmd]='count(count_over_time(container_cpu_usage_seconds_total{namespace="hpa-poc",container="testpmd"}[20s]))'
    [pods_draining]='sum(pmd_draining{namespace="hpa-poc"})'
    [lost]='sum(tg_lost_packets_total{namespace="hpa-poc"})'
    [rejected]='sum(tg_sessions_rejected_total{namespace="hpa-poc"})'
  )
  for name in "${!q[@]}"; do
    k get --raw "/api/v1/namespaces/monitoring/services/prometheus-server:80/proxy/api/v1/query_range?query=$(jq -rn --arg q "${q[$name]}" '$q|@uri')&start=$start&end=$end&step=5" \
      > "$LOG_DIR/prom/$name.json" || true
  done
  local py=${PLOT_PYTHON:-python3}
  if "$py" -c 'import matplotlib' 2>/dev/null; then
    "$py" "$ROOT/tools/plot_evidence.py" "$LOG_DIR" && say "chart: $LOG_DIR/hpa-dpdk-demo.png"
  else
    say "matplotlib not found (set PLOT_PYTHON); skipping chart, raw series in $LOG_DIR/prom"
  fi
}

collect_evidence() {
  banner "EVIDENCE"
  cleanup_bg; BG_PIDS=()
  mark t_end
  k -n "$NS" get events --field-selector involvedObject.kind=HorizontalPodAutoscaler,involvedObject.name=pmd-app \
    -o custom-columns=TIME:.lastTimestamp,REASON:.reason,MESSAGE:.message > "$LOG_DIR/hpa-events-pmd-app.txt" || true
  echo "HPA scaling events (pmd-app):"; sed 's/^/  /' "$LOG_DIR/hpa-events-pmd-app.txt"
  echo
  local stats; stats=$(tg stats)
  echo "$stats" > "$LOG_DIR/trafficgen-stats.json"
  echo "trafficgen final stats:"; echo "$stats" | jq -c '{sent, acked, lost, completed, rejected_sessions}'
  echo "$stats" | jq -r '.backends[] | "  backend \(.pod): sessions=\(.sessions) sent=\(.sent) acked=\(.acked) lost=\(.lost) rejected=\(.rejected_sessions) gone=\(.gone)"'
  echo
  echo "Drain sequences of scaled-in pods (from pod logs):"
  for f in "$LOG_DIR"/pods/pmd-app-*.log; do
    grep -q "DRAIN: entering" "$f" || continue
    echo "  --- $(basename "$f" .log)"
    grep -E "SIGNAL|DRAIN|EXIT" "$f" | sed 's/^/    /'
  done
  echo
  echo "Steering layer view (trafficgen):"
  grep -hE "STEER: backend .*(NOT READY|REMOVED)" "$LOG_DIR"/pods/trafficgen-*.log | sed 's/^/  /' || true
  echo
  echo "Prometheus: RX queue overflow drops per pod (still-running pods):"
  prom_query 'sum by (pod) (pmd_rx_queue_drops_total{namespace="hpa-poc"})' | sed 's/^/  /' || true
  echo "Prometheus: packets lost as seen by the generator (whole run):"
  prom_query 'max_over_time(tg_lost_packets_total{namespace="hpa-poc"}[2h])' | sed 's/^/  /' || true

  local lost rejected forced drained
  lost=$(echo "$stats" | jq '.lost')
  rejected=$(echo "$stats" | jq '.rejected_sessions')
  forced=$(cat "$LOG_DIR"/pods/pmd-app-*.log | grep -oE "closed_forced=[0-9]+" | awk -F= '{s+=$2} END {print s+0}')
  drained=$(grep -l "DRAIN: complete" "$LOG_DIR"/pods/pmd-app-*.log 2>/dev/null | wc -l)
  {
    echo "part2_max_replicas=$MAX_SEEN"
    echo "part2_final_replicas=$(hpa_replicas pmd-app)"
    echo "part2_pods_drained=$drained"
    echo "part2_lost_packets=$lost"
    echo "part2_rejected_sessions=$rejected"
    echo "part2_forced_session_closes=$forced"
  } >> "$LOG_DIR/summary.env"
  echo
  cat "$LOG_DIR/summary.env"
  local verdict=0
  if [[ "$lost" == "0" && "$rejected" == "0" && "$forced" == "0" && "$MAX_SEEN" -ge 3 && "$(hpa_replicas pmd-app)" == "1" && "$drained" -ge 1 ]]; then
    say "PART 2 RESULT: PASS - scaled 1 -> $MAX_SEEN -> 1 on PPS/sessions; $drained pods drained; 0 packets lost, 0 sessions rejected/forced"
  else
    say "PART 2 RESULT: FAIL - see $LOG_DIR"
    verdict=1
  fi
  export_series
  say "logs: $LOG_DIR"
  return $verdict
}

case "${1:-all}" in
  setup) setup ;;
  part1) part1 ;;
  part2) part2 ;;
  evidence) collect_evidence ;;
  all) setup; part1; part2 ;;
  *) echo "usage: $0 [setup|part1|part2|all]"; exit 2 ;;
esac
