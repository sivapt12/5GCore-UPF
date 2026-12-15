#!/usr/bin/env bash
# HPA for DPDK poll-mode apps: kind PoC.
#
#   ./demo.sh setup   kind cluster, images, metrics-server, Prometheus, Prometheus Adapter, VF pool
#   ./demo.sh part1   cgroup-CPU HPA on real dpdk-testpmd: scales out at 0 PPS (anti-pattern)
#   ./demo.sh part2   useful-CPU-utilisation HPA: ANY pod > 60% scales out (hot spot),
#                     C0 < 1% on ALL vCPUs of ALL pods scales in (drain-safe),
#                     plus an interrupt-mode pod with a plain Resource CPU HPA
#   ./demo.sh all     setup + part1 + part2 (default)
#
# Env: CLUSTER (hpa-dpdk), SCALE_DOWN_WINDOW (300), HOT_SESSIONS (60),
#      HOT_PPS (60), LOW_SESSIONS (4), LOW_PPS (1), VF_POOL (4), LOG_DIR.
# Thresholds (60% / 1%) live only in monitoring/prometheus-values.yaml.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CLUSTER=${CLUSTER:-hpa-dpdk}
NS=hpa-poc
SCALE_DOWN_WINDOW=${SCALE_DOWN_WINDOW:-300}
HOT_SESSIONS=${HOT_SESSIONS:-60}
HOT_PPS=${HOT_PPS:-60}
LOW_SESSIONS=${LOW_SESSIONS:-4}
LOW_PPS=${LOW_PPS:-1}
MIN_REPLICAS=2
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
  echo "time | replicas(current/desired) | signal | per-pod util% (avg vCPU C0) | per-pod max-vCPU C0% | pods" > "$LOG_DIR/hpa-timeline.log"
  : > "$LOG_DIR/replicas.tsv"
  while true; do
    local line pods util c0 desired
    line=$(k -n "$NS" get hpa pmd-app -o jsonpath='{.status.currentReplicas}/{.status.desiredReplicas} | {.status.currentMetrics[0].external.current.value}' 2>/dev/null || true)
    desired=$(k -n "$NS" get hpa pmd-app -o jsonpath='{.status.desiredReplicas}' 2>/dev/null || true)
    [[ -n "$desired" ]] && echo "$(date -u +%s) $desired" >> "$LOG_DIR/replicas.tsv"
    util=$(prom_query 'pmd:pod_cpu_util:percent{app="pmd-app"}' 2>/dev/null | awk '{printf "%s=%.1f ", substr($1, length($1)-4), $2}')
    c0=$(prom_query 'pmd:pod_c0_max_vcpu:percent{app="pmd-app"}' 2>/dev/null | awk '{printf "%s=%.2f ", substr($1, length($1)-4), $2}')
    pods=$(k -n "$NS" get pods -l app=pmd-app --no-headers 2>/dev/null | awk '{printf "%s:%s:%s ", substr($1, length($1)-4), $2, $3}')
    echo "$(ts) | $line | $util | $c0 | $pods" >> "$LOG_DIR/hpa-timeline.log"
    sleep 5
  done
}

show_state() {
  echo "--- [$(ts)]"
  k -n "$NS" get hpa pmd-app --no-headers 2>/dev/null || true
  k -n "$NS" get pods -l app=pmd-app -o wide --no-headers 2>/dev/null | awk '{print "   ", $1, $2, $3, $6}'
  k -n "$NS" logs deploy/trafficgen --tail=1 2>/dev/null | sed 's/^/    tg: /' || true
  signal_state
}

prom_scalar() { prom_query "$1" 2>/dev/null | awk 'NR==1 {printf "%.2f", $2}'; }
signal_state() {
  local util c0
  util=$(prom_query 'pmd:pod_cpu_util:percent{app="pmd-app"}' 2>/dev/null | awk '{printf "%s=%.1f%% ", substr($1, length($1)-4), $2}')
  c0=$(prom_query 'pmd:pod_c0_max_vcpu:percent{app="pmd-app"}' 2>/dev/null | awk '{printf "%s=%.2f%% ", substr($1, length($1)-4), $2}')
  echo "    useful CPU util per pod: ${util}| avg=$(prom_scalar 'avg(pmd:pod_cpu_util:percent{app="pmd-app"})')% max=$(prom_scalar 'pmd:cpu_util_max_pod:percent{app="pmd-app"}')%"
  echo "    max-vCPU C0 per pod: ${c0}| max over all vCPUs=$(prom_scalar 'pmd:c0_max_all_vcpus:percent{app="pmd-app"}')%  => pmd_scaling_signal=$(prom_scalar 'pmd:scaling_signal{app="pmd-app"}')"
}

pod_count() { k -n "$NS" get pods -l app=pmd-app --no-headers 2>/dev/null | wc -l; }
ready_count() { k -n "$NS" get deploy pmd-app -o jsonpath='{.status.readyReplicas}' 2>/dev/null; }
tg() { k -n "$NS" exec deploy/trafficgen -- /usr/local/bin/trafficgen "$@"; }

MAX_SEEN=1
track_max() { local r; r=$(hpa_replicas pmd-app); [[ -n "$r" ]] && (( r > MAX_SEEN )) && MAX_SEEN=$r; true; }

scaled_to() { track_max; [[ "$(hpa_replicas pmd-app)" == "$1" && "$(ready_count)" == "$1" ]]; }
fully_scaled_in() { track_max; show_state; [[ "$(pod_count)" == "$MIN_REPLICAS" && "$(hpa_replicas pmd-app)" == "$MIN_REPLICAS" ]]; }
hpa_desired() { k -n "$NS" get hpa pmd-app -o jsonpath='{.status.desiredReplicas}' 2>/dev/null; }

part2() {
  banner "PART 2: useful-CPU-utilisation HPA (max across pods out, all-vCPU C0 in)"
  mark t_part2_start
  k apply -f "$ROOT/k8s/00-namespace.yaml"
  k -n "$NS" delete hpa pmd-app pmd-app-irq-cpu --ignore-not-found
  k -n "$NS" delete deploy pmd-app pmd-app-irq trafficgen --ignore-not-found --cascade=foreground --wait=true
  k apply -f "$ROOT/k8s/pmd-app/pmd-app.yaml" -f "$ROOT/k8s/pmd-app/pmd-app-irq.yaml" -f "$ROOT/k8s/trafficgen/trafficgen.yaml"
  if [[ "$SCALE_DOWN_WINDOW" != "300" ]]; then
    k -n "$NS" patch hpa pmd-app --type=merge -p "{\"spec\":{\"behavior\":{\"scaleDown\":{\"stabilizationWindowSeconds\":$SCALE_DOWN_WINDOW}}}}"
  fi
  local t_out t_in
  wait_until 120 5 "threshold recording rules loaded" bash -c "[[ -n \"\$(kubectl --context kind-$CLUSTER get --raw '/api/v1/namespaces/monitoring/services/prometheus-server:80/proxy/api/v1/query?query=hpa_poc:scale_in_c0_threshold:percent' | jq -r '.data.result[0].value[1] // empty')\" ]]"
  t_out=$(prom_query 'hpa_poc:scale_out_cpu_util_threshold:percent' | awk '{print $2}')
  t_in=$(prom_query 'hpa_poc:scale_in_c0_threshold:percent' | awk '{print $2}')
  echo "scale_out_threshold=$t_out" >> "$LOG_DIR/summary.env"
  echo "scale_in_threshold=$t_in" >> "$LOG_DIR/summary.env"
  say "thresholds (single source: monitoring/prometheus-values.yaml): scale out if ANY pod util > ${t_out}%, scale in if C0 < ${t_in}% on ALL vCPUs of ALL pods"
  say "HPA minReplicas=$(k -n "$NS" get hpa pmd-app -o jsonpath='{.spec.minReplicas}') scaleDown.stabilizationWindowSeconds=$(k -n "$NS" get hpa pmd-app -o jsonpath='{.spec.behavior.scaleDown.stabilizationWindowSeconds}')"
  follow_logs & BG_PIDS+=($!)
  hpa_timeline & BG_PIDS+=($!)
  k -n "$NS" rollout status deploy/trafficgen --timeout=180s
  k -n "$NS" rollout status deploy/pmd-app --timeout=180s
  k -n "$NS" rollout status deploy/pmd-app-irq --timeout=180s

  banner "2a. readiness gating (EAL -> VF bind -> mempool -> workers)"
  local p0; p0=$(k -n "$NS" get pods -l app=pmd-app -o jsonpath='{.items[0].metadata.name}')
  k -n "$NS" logs "$p0" | grep -E "starting|INIT|READY"
  say "pod started=$(k -n "$NS" get pod "$p0" -o jsonpath='{.status.startTime}') Ready=$(k -n "$NS" get pod "$p0" -o jsonpath='{.status.conditions[?(@.type=="Ready")].lastTransitionTime}')"

  banner "2b. idle: polling PMD burns its full CPU, useful utilisation ~0, HPA holds the floor"
  wait_until 180 5 "external metrics API serving pmd_scaling_signal" \
    bash -c "kubectl --context kind-$CLUSTER get --raw '/apis/external.metrics.k8s.io/v1beta1/namespaces/$NS/pmd_scaling_signal?labelSelector=app%3Dpmd-app' 2>/dev/null | grep -q '\"value\"'"
  wait_until 180 5 "HPA has a metric value" bash -c "kubectl --context kind-$CLUSTER -n $NS get hpa pmd-app -o jsonpath='{.status.currentMetrics[0].external.current.value}' | grep -q ."
  wait_until 120 5 "HPA at minReplicas=$MIN_REPLICAS" scaled_to "$MIN_REPLICAS"
  sleep 30
  k -n "$NS" top pods -l 'app in (pmd-app,pmd-app-irq)' || true
  k -n "$NS" get hpa
  signal_state
  k get --raw "/apis/external.metrics.k8s.io/v1beta1/namespaces/$NS/pmd_scaling_signal?labelSelector=app%3Dpmd-app" | jq -c '.items[] | {metric: .metricName, labels: .metricLabels, value}'
  say "=> polling pods: cgroup CPU = limit (a Resource CPU HPA would scale them out, cf. part 1); useful C0 < ${t_in}% on all vCPUs -> signal 0 -> held at minReplicas=$(hpa_replicas pmd-app)."
  say "=> interrupt-mode pod: cgroup CPU ~0, so its plain Resource CPU HPA (60%) correctly stays at $(hpa_replicas pmd-app-irq-cpu)."
  echo "part2_idle_replicas=$(hpa_replicas pmd-app)" >> "$LOG_DIR/summary.env"
  echo "irq_cpu_hpa_replicas_at_idle=$(hpa_replicas pmd-app-irq-cpu)" >> "$LOG_DIR/summary.env"
  echo "irq_cpu_hpa_utilisation_at_idle=$(k -n "$NS" get hpa pmd-app-irq-cpu -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}')" >> "$LOG_DIR/summary.env"

  banner "2c. HOT SPOT: ${HOT_SESSIONS} sessions x ${HOT_PPS} pps all pinned to ONE pod, the others idle"
  mark t_hot_spot
  tg load --sessions "$HOT_SESSIONS" --pps "$HOT_PPS" --steer pin
  local start=$SECONDS snap=""
  until scaled_to "$VF_POOL"; do
    if [[ -z "$snap" ]] && (( $(hpa_desired || echo 0) > MIN_REPLICAS )); then
      snap=1; mark t_first_scale_out
      local avg mx
      avg=$(prom_scalar 'avg(pmd:pod_cpu_util:percent{app="pmd-app"} and on(pod) pmd_ready{app="pmd-app"} == 1)')
      mx=$(prom_scalar 'pmd:cpu_util_max_pod:percent{app="pmd-app"}')
      echo "hot_spot_avg_util=$avg" >> "$LOG_DIR/summary.env"
      echo "hot_spot_max_util=$mx" >> "$LOG_DIR/summary.env"
      say "FIRST SCALE-OUT after $((SECONDS - start))s: average util across ready pods=${avg}% (< ${t_out}%: an average-based HPA would NOT scale), max=${mx}% (> ${t_out}%)"
    fi
    show_state
    (( SECONDS - start > 420 )) && { say "did not reach $VF_POOL replicas"; break; }
    sleep 10
  done
  show_state
  say "hot-spot scale-out ${MIN_REPLICAS} -> $(hpa_replicas pmd-app) took $((SECONDS - start))s (one pod above ${t_out}% is enough; pinning keeps it hot, so it continues to maxReplicas)"

  banner "2d. SPREAD: same load, new sessions hashed over all ready pods -> dead band -> hold"
  mark t_spread
  tg load --steer hash
  local before; before=$(hpa_replicas pmd-app)
  start=$SECONDS
  while (( SECONDS - start < 120 )); do show_state; sleep 20; done
  echo "spread_replicas_before=$before" >> "$LOG_DIR/summary.env"
  echo "spread_replicas_after=$(hpa_replicas pmd-app)" >> "$LOG_DIR/summary.env"
  say "after spreading: replicas $before -> $(hpa_replicas pmd-app) (no flapping between ${t_in}% and ${t_out}%)"
  tg stats | jq -c '.backends[] | {pod, ready, active, sessions, lost}'

  banner "2e. LOAD DROP: ${LOW_SESSIONS} sessions x ${LOW_PPS} pps -> C0 < ${t_in}% on all vCPUs -> scale-in"
  mark t_load_drop
  tg load --sessions "$LOW_SESSIONS" --pps "$LOW_PPS"
  wait_until 180 5 "C0 below ${t_in}% on every vCPU of every pod (signal 0)" \
    bash -c "[[ \"\$(kubectl --context kind-$CLUSTER get --raw '/api/v1/namespaces/monitoring/services/prometheus-server:80/proxy/api/v1/query?query=pmd:scaling_signal%7Bapp%3D%22pmd-app%22%7D' | jq -r '.data.result[0].value[1] // empty')\" == 0 ]]"
  mark t_c0_below
  signal_state
  say "expect: HPA waits ${SCALE_DOWN_WINDOW}s (stabilization), then removes 1 pod / 30s down to minReplicas=$MIN_REPLICAS; each victim drains before exit"
  start=$SECONDS
  local first_in=""
  until fully_scaled_in; do
    [[ -z "$first_in" ]] && (( $(hpa_desired || echo 99) < VF_POOL )) && { first_in=1; mark t_first_scale_in; say "first scale-in decision $((SECONDS - start))s after C0 fell below ${t_in}%"; }
    (( SECONDS - start > SCALE_DOWN_WINDOW + 600 )) && { say "scale-in did not complete"; break; }
    sleep 15
  done
  say "scale-in finished $((SECONDS - start))s after C0 fell below ${t_in}%"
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
    [util]='pmd:pod_cpu_util:percent{app="pmd-app"}'
    [c0max]='pmd:pod_c0_max_vcpu:percent{app="pmd-app"}'
    [signal]='pmd:scaling_signal{app="pmd-app"}'
    [pps]='sum by (pod) (rate(pmd_rx_packets_total{namespace="hpa-poc"}[30s]))'
    [sessions]='sum by (pod) (pmd_active_sessions{namespace="hpa-poc"})'
    [pods_ready]='sum(pmd_ready{namespace="hpa-poc",app="pmd-app"})'
    [pods_testpmd]='count(count_over_time(container_cpu_usage_seconds_total{namespace="hpa-poc",container="testpmd"}[20s]))'
    [pods_draining]='sum(pmd_draining{namespace="hpa-poc",app="pmd-app"})'
    [lost]='sum(tg_lost_packets_total{namespace="hpa-poc"})'
    [rejected]='sum(tg_sessions_rejected_total{namespace="hpa-poc"})'
  )
  for name in "${!q[@]}"; do
    k get --raw "/api/v1/namespaces/monitoring/services/prometheus-server:80/proxy/api/v1/query_range?query=$(jq -rn --arg q "${q[$name]}" '$q|@uri')&start=$start&end=$end&step=5" \
      > "$LOG_DIR/prom/$name.json" || true
  done
  k get --raw "/api/v1/namespaces/monitoring/services/prometheus-server:80/proxy/api/v1/query_range?query=$(jq -rn --arg q 'pmd:vcpu_c0:percent{app="pmd-app"}' '$q|@uri')&start=$start&end=$end&step=5" \
    > "$LOG_DIR/prom/vcpu_c0.json" || true
  [[ -s "$LOG_DIR/replicas.tsv" ]] && jq -Rn '{data: {result: [{metric: {}, values: [inputs | split(" ") | [(.[0] | tonumber), .[1]]]}]}}' \
    < "$LOG_DIR/replicas.tsv" > "$LOG_DIR/prom/replicas.json"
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
  local since; since=$(date -u -d "@$(grep -m1 '^t_part2_start=' "$LOG_DIR/summary.env" | cut -d= -f2)" +%FT%TZ)
  k -n "$NS" get events --field-selector involvedObject.kind=HorizontalPodAutoscaler,involvedObject.name=pmd-app -o json \
    | jq -r --arg since "$since" '["TIME","REASON","MESSAGE"], (.items | sort_by(.lastTimestamp)[] | select(.lastTimestamp >= $since) | [.lastTimestamp, .reason, .message]) | @tsv' \
    > "$LOG_DIR/hpa-events-pmd-app.txt" || true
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
  # shellcheck disable=SC1090
  source <(grep -E '^(scale_|hot_spot_|spread_|part2_idle|irq_)' "$LOG_DIR/summary.env")
  local verdict=0 hot_ok spread_ok
  hot_ok=$(awk -v a="${hot_spot_avg_util:-999}" -v m="${hot_spot_max_util:-0}" -v t="${scale_out_threshold:-60}" 'BEGIN {print (a < t && m > t) ? 1 : 0}')
  spread_ok=$([[ "${spread_replicas_before:-x}" == "${spread_replicas_after:-y}" ]] && echo 1 || echo 0)
  echo "check_idle_floor=$([[ "${part2_idle_replicas:-}" == "$MIN_REPLICAS" ]] && echo 1 || echo 0) check_hot_spot_max_not_avg=$hot_ok check_spread_hold=$spread_ok check_irq_cpu_hpa_idle=$([[ "${irq_cpu_hpa_replicas_at_idle:-}" == "1" ]] && echo 1 || echo 0)"
  if [[ "$lost" == "0" && "$rejected" == "0" && "$forced" == "0" && "$MAX_SEEN" -ge 3 && "$(hpa_replicas pmd-app)" == "$MIN_REPLICAS" && "$drained" -ge 1 \
        && "${part2_idle_replicas:-}" == "$MIN_REPLICAS" && "$hot_ok" == "1" && "$spread_ok" == "1" && "${irq_cpu_hpa_replicas_at_idle:-}" == "1" ]]; then
    say "PART 2 RESULT: PASS - idle held at $MIN_REPLICAS; one hot pod (avg ${hot_spot_avg_util}% / max ${hot_spot_max_util}%) scaled $MIN_REPLICAS -> $MAX_SEEN; spread held; C0 < ${scale_in_threshold}% on all vCPUs scaled in to $MIN_REPLICAS; $drained pods drained; 0 packets lost, 0 sessions rejected/forced"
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
