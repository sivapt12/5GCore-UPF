#!/bin/bash
# ============================================================
# upf_entrypoint.sh
# Self-starting UPF container entrypoint for HPA-managed pods.
#
# Replaces the out-of-band flow (k8s_upf_runner.py -> kubectl exec
# launch_upf.sh) which never reaches pods created later by an HPA:
#   1. discover the ConnectX-7 N4/N6 VF PCI addresses injected by the device
#      plugin and check the mlx5 bifurcated prerequisites (mlx5_core bound,
#      RDMA device + uverbs visible in the pod)
#   2. read the per-replica N3/N4/N6 addresses from the Multus
#      network-status annotation (downward API file)
#   3. discover the exclusive CPUs granted by the static CPU manager
#   4. generate startup.conf + UPF CLI with upf_k8s_vpp_conf.sh
#   5. start the control API (eth0) and VPP; once VPP has created tap3,
#      wire it to the n3-net macvlan (tc mirred, both directions)
#   6. on SIGTERM (sent after the preStop drain), stop VPP cleanly
# ============================================================
set -euo pipefail

SCRIPTS=${UPF_SCRIPTS:-/5gupf/scripts}
LC_DIR="$SCRIPTS/k8s-lifecycle"
RUN_DIR=${UPF_RUN_DIR:-/run/vpp}
CONF_DIR=${UPF_CONF_DIR:-/etc}
SYSFS_ROOT=${UPF_SYSFS_ROOT:-/sys}
DEV_ROOT=${UPF_DEV_ROOT:-/dev}
VPP_BIN=${UPF_VPP_BIN:-vpp}
POD_ID=${UPF_POD_ID:-}
N4_RESOURCE=${UPF_N4_RESOURCE:-openshift.io/mlx_vf_n4_dpdk}
N6_RESOURCE=${UPF_N6_RESOURCE:-openshift.io/mlx_vf_n6_dpdk}
NET_STATUS=${UPF_NETWORK_STATUS_FILE:-/etc/podinfo/network-status}
N3_IF=${UPF_N3_IF:-n3-net}
N4_IF=${UPF_N4_IF:-n4-net}
N6_IF=${UPF_N6_IF:-n6-net}

log() { echo "$(date -u '+%F %T') upf-entrypoint: $*"; }
die() { log "ERROR: $*" >&2; exit 1; }

# openshift.io/mlx_vf_n4_dpdk -> PCIDEVICE_OPENSHIFT_IO_MLX_VF_N4_DPDK
pci_env_for() { echo "PCIDEVICE_$(echo "$1" | tr '[:lower:]./-' '[:upper:]___')"; }

pci_for() {
  local var; var=$(pci_env_for "$1")
  local val=${!var:-}
  [[ -n "$val" ]] || die "$var not set; is the SR-IOV device plugin allocating $1?"
  echo "${val%%,*}"
}

# mlx5 bifurcated: the VF must stay on mlx5_core and expose its RDMA device
# (DPDK opens it through libibverbs); vfio-pci/uio would break the mlx5 PMD.
check_mlx5_vf() {
  local pci=$1 drv rdma
  drv=$(basename "$(readlink -f "${SYSFS_ROOT}/bus/pci/devices/$pci/driver")" 2>/dev/null || true)
  [[ "$drv" == "mlx5_core" ]] || die "$pci bound to '${drv:-none}', expected mlx5_core (deviceType netdevice + isRdma)"
  rdma=$(ls "${SYSFS_ROOT}/bus/pci/devices/$pci/infiniband" 2>/dev/null | head -1 || true)
  [[ -n "$rdma" ]] || die "$pci has no RDMA device (mlx5_ib loaded? isRdma: true? rdmaMode exclusive?)"
  compgen -G "${DEV_ROOT}/infiniband/uverbs*" >/dev/null || die "no ${DEV_ROOT}/infiniband/uverbs* in the pod (device plugin isRdma mount missing)"
  echo "$rdma"
}

# network-status -> "<ip>/<prefix> <mac>" of the attachment with that interface
net_attr() {
  python3 - "$NET_STATUS" "$1" <<'EOF'
import json, sys
path, ifname = sys.argv[1], sys.argv[2]
for net in json.load(open(path)):
    if net.get("interface") == ifname and net.get("ips"):
        print(net["ips"][0], net.get("mac", ""))
        sys.exit(0)
sys.exit(1)
EOF
}

cidr_of() { # kernel prefix length for an address configured by IPAM
  ip -o -4 addr show dev "$1" | awk '{print $4}' | head -1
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

PCI_N4=$(pci_for "$N4_RESOURCE")
PCI_N6=$(pci_for "$N6_RESOURCE")
RDMA_N4=$(check_mlx5_vf "$PCI_N4")
RDMA_N6=$(check_mlx5_vf "$PCI_N6")
printf '%s %s %s\n' "$PCI_N4" "$N4_IF" "$RDMA_N4" > "$RUN_DIR/vf_n4"
printf '%s %s %s\n' "$PCI_N6" "$N6_IF" "$RDMA_N6" > "$RUN_DIR/vf_n6"

[[ -f "$NET_STATUS" ]] || die "$NET_STATUS missing (downward API volume of k8s.v1.cni.cncf.io/network-status)"
read -r N3_IP N3_MAC < <(net_attr "$N3_IF") || die "no address for $N3_IF in network-status"
read -r N4_IP _ < <(net_attr "$N4_IF") || die "no address for $N4_IF in network-status"
read -r N6_IP _ < <(net_attr "$N6_IF") || die "no address for $N6_IF in network-status"
N3_CIDR=$(cidr_of "$N3_IF"); N4_CIDR=$(cidr_of "$N4_IF"); N6_CIDR=$(cidr_of "$N6_IF")
N3_CIDR=${N3_CIDR:-$N3_IP/24}; N4_CIDR=${N4_CIDR:-$N4_IP/24}; N6_CIDR=${N6_CIDR:-$N6_IP/24}
N3_MAC=${N3_MAC:-$(cat "/sys/class/net/$N3_IF/address")}

# VPP owns the addresses. The kernel netdevs keep link only: n3-net is the
# macvlan feeding tap3, n4-net/n6-net are the mlx5 VF netdevs whose traffic
# the DPDK mlx5 PMD steers to its own queues.
for ifc in "$N3_IF" "$N4_IF" "$N6_IF"; do
  ip addr flush dev "$ifc"
  ip link set "$ifc" up
done
sysctl -qw "net.ipv6.conf.$N3_IF.disable_ipv6=1" || true
echo "$N3_CIDR $N3_MAC" > "$RUN_DIR/n3"

# Same split as k8s_pod_app_launcher.py: first CPU = VPP main core, all
# others are workers; each worker polls one N6 queue and one tap3 queue.
CPUSET=${UPF_CPUSET:-$(cat /sys/fs/cgroup/cpuset.cpus.effective 2>/dev/null || cat /sys/fs/cgroup/cpuset/cpuset.effective_cpus)}
read -ra CPUS <<< "$(expand_cpus "$CPUSET")"
(( ${#CPUS[@]} >= 2 )) || die "need >= 2 exclusive CPUs, got '${CPUSET}' (static CPU manager + Guaranteed QoS?)"
MAIN_CORE=${CPUS[0]}
WORKERS=$(join "${CPUS[@]:1}")
echo $(( ${#CPUS[@]} - 1 )) > "$RUN_DIR/expected_workers"

DEFAULT_NODE_ID="vpp-upf.node.5gcn.mnc95.mcc208.3gppnetwork.org"
if [[ -n "${POD_NAME:-}" ]]; then
  DEFAULT_NODE_ID="${POD_NAME}.upf.node.5gcn.mnc95.mcc208.3gppnetwork.org"
fi
NODE_ID="${UPF_NODE_ID:-$DEFAULT_NODE_ID}"

log "N3 tap3<-$N3_IF $N3_CIDR mac $N3_MAC | N4 $PCI_N4 ($RDMA_N4) $N4_CIDR | N6 $PCI_N6 ($RDMA_N6) $N6_CIDR | main=$MAIN_CORE workers=$WORKERS node_id=$NODE_ID rx_mode=${UPF_RX_MODE:-polling} pmd_mgmt=${UPF_PMD_MGMT:-off}"

POD_ID="$POD_ID" UPF_CONF_DIR="$CONF_DIR" PCI_N4="$PCI_N4" PCI_N6="$PCI_N6" MAIN_CORE="$MAIN_CORE" WORKERS="$WORKERS" \
RX_MODE="${UPF_RX_MODE:-polling}" PMD_MGMT="${UPF_PMD_MGMT:-off}" NODE_ID="$NODE_ID" \
N3_CIDR="$N3_CIDR" N3_MAC="$N3_MAC" N3_GW="${UPF_N3_GW:-192.168.72.1}" \
N4_CIDR="$N4_CIDR" N4_GW="${UPF_N4_GW:-192.168.70.1}" \
N6_CIDR="$N6_CIDR" N6_GW="${UPF_N6_GW:-192.168.73.1}" \
  "$LC_DIR/upf_k8s_vpp_conf.sh"

python3 "$LC_DIR/upf_ctl_api.py" &
CTL_PID=$!

"$VPP_BIN" -c "${CONF_DIR}/startup${POD_ID}.conf" &
VPP_PID=$!
log "VPP started pid=$VPP_PID; readiness gated by upf_ready.sh"

# L2 wire between the macvlan and VPP's tap: prefer bidirectional tc ingress
# mirred redirect; fall back to a Linux L2 bridge (br-n3) when the kernel
# lacks cls_matchall/act_mirred. In both modes the kernel neither routes nor
# answers ARP for the N3 address (tap3 owns the macvlan's MAC and N3 IP).
wire_n3() {
  for _ in $(seq 1 120); do
    [[ -d /sys/class/net/vpp-n3 ]] && break
    sleep 1
  done
  [[ -d /sys/class/net/vpp-n3 ]] || { log "ERROR: VPP did not create vpp-n3"; return 1; }
  ip link set vpp-n3 up
  if tc qdisc replace dev "$N3_IF" clsact 2>/dev/null \
     && tc qdisc replace dev vpp-n3 clsact 2>/dev/null \
     && tc filter replace dev "$N3_IF" ingress pref 1 matchall action mirred egress redirect dev vpp-n3 2>/dev/null \
     && tc filter replace dev vpp-n3 ingress pref 1 matchall action mirred egress redirect dev "$N3_IF" 2>/dev/null; then
    echo "tc" > "$RUN_DIR/n3_wired"
    log "N3: $N3_IF <-> vpp-n3 wired (tc mirred)"
  else
    ip link show br-n3 >/dev/null 2>&1 || ip link add br-n3 type bridge
    ip link set br-n3 up
    ip link set "$N3_IF" master br-n3
    ip link set vpp-n3 master br-n3
    echo "bridge" > "$RUN_DIR/n3_wired"
    log "N3: $N3_IF <-> vpp-n3 wired (L2 bridge br-n3)"
  fi
}
wire_n3 &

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
