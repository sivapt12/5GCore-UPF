#!/bin/bash
# ============================================================
# upf_entrypoint.sh
# Self-starting UPF container entrypoint for HPA-managed pods.
#
# Replaces the out-of-band flow (k8s_upf_runner.py -> kubectl exec
# launch_upf.sh) which never reaches pods created later by an HPA:
#   1. discover the SR-IOV VF PCI addresses injected by the device plugin
#   2. discover the exclusive CPUs granted by the static CPU manager
#   3. generate the UPF CLI config + VPP startup.conf with the existing
#      vpp_upf_config.sh / generate_vpp_conf.sh
#   4. start the control API (eth0) and VPP, then wait
#   5. on SIGTERM (sent after the preStop drain), stop VPP cleanly
# ============================================================
set -euo pipefail

SCRIPTS=${UPF_SCRIPTS:-/5gupf/scripts}
LC_DIR="$SCRIPTS/k8s-lifecycle"
RUN_DIR=${UPF_RUN_DIR:-/run/vpp}
POD_ID=${UPF_POD_ID:-}
PMD_MGMT=${UPF_PMD_MGMT:-off}
N3_RESOURCE=${UPF_N3_RESOURCE:-intel.com/mlx_vf_n3_dpdk}
N6_RESOURCE=${UPF_N6_RESOURCE:-intel.com/mlx_vf_n6_dpdk}

log() { echo "$(date -u '+%F %T') upf-entrypoint: $*"; }

# intel.com/mlx_vf_n3_dpdk -> PCIDEVICE_INTEL_COM_MLX_VF_N3_DPDK
pci_env_for() { echo "PCIDEVICE_$(echo "$1" | tr '[:lower:]./-' '[:upper:]___')"; }

pci_for() {
  local var; var=$(pci_env_for "$1")
  local val=${!var:-}
  if [[ -z "$val" ]]; then
    log "ERROR: $var not set; is the SR-IOV device plugin allocating $1?"
    exit 1
  fi
  echo "${val%%,*}"
}

expand_cpus() {
  local out=() part
  IFS=',' read -ra parts <<< "$1"
  for part in "${parts[@]}"; do
    if [[ "$part" == *-* ]]; then
      for ((c=${part%-*}; c<=${part#*-}; c++)); do out+=("$c"); done
    else
      out+=("$part")
    fi
  done
  echo "${out[@]}"
}

join() { local IFS=,; echo "$*"; }

mkdir -p "$RUN_DIR"
rm -f "$RUN_DIR/draining" "$RUN_DIR/drained"

PCI_N3=$(pci_for "$N3_RESOURCE")
PCI_N6=$(pci_for "$N6_RESOURCE")

# Same split as k8s_pod_app_launcher.py: first CPU = VPP main core, the rest
# split evenly between N3 and N6 workers (one RX queue per worker).
CPUSET=$(cat /sys/fs/cgroup/cpuset.cpus.effective 2>/dev/null || cat /sys/fs/cgroup/cpuset/cpuset.effective_cpus)
read -ra CPUS <<< "$(expand_cpus "$CPUSET")"
if (( ${#CPUS[@]} < 3 )); then
  log "ERROR: need >= 3 exclusive CPUs, got '${CPUSET}' (static CPU manager + Guaranteed QoS?)"
  exit 1
fi
MAIN_CORE=${CPUS[0]}
REST=("${CPUS[@]:1}")
HALF=$(( ${#REST[@]} / 2 ))
WORKERS_N3=$(join "${REST[@]:0:$HALF}")
WORKERS_N6=$(join "${REST[@]:$HALF}")
echo $(( ${#REST[@]} )) > "$RUN_DIR/expected_workers"

log "N3=$PCI_N3 N6=$PCI_N6 main=$MAIN_CORE n3_workers=$WORKERS_N3 n6_workers=$WORKERS_N6 pmd_mgmt=$PMD_MGMT"

"$SCRIPTS/vpp/vpp_upf_config.sh" generate "$POD_ID"
"$SCRIPTS/vpp/generate_vpp_conf.sh" "$POD_ID" "$PCI_N3" "$PCI_N6" "$WORKERS_N3" "$WORKERS_N6" "$MAIN_CORE" "$PMD_MGMT"

python3 "$LC_DIR/upf_ctl_api.py" &
CTL_PID=$!

vpp -c "/etc/startup${POD_ID}.conf" &
VPP_PID=$!
log "VPP started pid=$VPP_PID; readiness gated by upf_ready.sh"

shutdown() {
  log "SIGTERM: stopping VPP (preStop drain has already run)"
  kill -TERM "$VPP_PID" 2>/dev/null || true
  wait "$VPP_PID" 2>/dev/null || true
  kill -TERM "$CTL_PID" 2>/dev/null || true
  touch "$RUN_DIR/drained"
  log "exit"
  exit 0
}
trap shutdown TERM INT

rc=0
wait "$VPP_PID" || rc=$?
log "VPP exited unexpectedly rc=$rc"
kill -TERM "$CTL_PID" 2>/dev/null || true
exit "$rc"
