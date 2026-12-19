#!/bin/bash
# ============================================================
# upf_k8s_vpp_conf.sh
# VPP startup.conf + UPF CLI (exec) file for an HPA-managed UPF pod with
#   N3 = tapv2 (tap3, host side vpp-n3, wired to the n3-net macvlan)
#   N4 = ConnectX-7 VF (DPDK mlx5 PMD, bifurcated)   -> PFCP endpoint
#   N6 = ConnectX-7 VF (DPDK mlx5 PMD, bifurcated)
# Kubernetes counterpart of scripts/vpp/generate_vpp_conf.sh and
# vpp_upf_config.sh (which keep the bare-metal N3/N6-DPDK, N4-tap layout).
# All inputs come from the environment (set by upf_entrypoint.sh):
#   POD_ID PCI_N4 PCI_N6 MAIN_CORE WORKERS(csv) RX_MODE PMD_MGMT
#   N3_CIDR N3_MAC N3_GW N4_CIDR N4_GW N6_CIDR N6_GW NODE_ID
#   N3_MTU(1500) N6_MTU(1500) UPF_RUN_DIR(/run/vpp)
# RX_MODE:
#   polling   - classic PMD: workers spin, cgroup CPU = 100% at any load
#   adaptive  - VPP switches each rx queue to interrupt when idle and back to
#               polling under load: cgroup CPU and hardware C0 follow load
#   interrupt - always interrupt-driven (lowest CPU, highest latency)
# PMD_MGMT=on adds DPDK "pmd-mgmt monitor" (AMD patches: MWAITX on the mlx5
# CQ, fixed for mlx5 by patches/dpdk/0005): polling workers sleep in C1 while
# their queue is empty, so hardware C0 also follows load.
# ============================================================
set -euo pipefail

: "${PCI_N4:?}" "${PCI_N6:?}" "${MAIN_CORE:?}" "${WORKERS:?}"
: "${N3_CIDR:?}" "${N3_MAC:?}" "${N3_GW:?}" "${N4_CIDR:?}" "${N4_GW:?}" "${N6_CIDR:?}" "${N6_GW:?}"
POD_ID=${POD_ID:-}
RUN_DIR=${UPF_RUN_DIR:-/run/vpp}
CONF_DIR=${UPF_CONF_DIR:-/etc}
RX_MODE=${RX_MODE:-polling}
PMD_MGMT=${PMD_MGMT:-off}
NODE_ID=${NODE_ID:-vpp-upf.node.5gcn.mnc95.mcc208.3gppnetwork.org}
N3_MTU=${N3_MTU:-1500}
N6_MTU=${N6_MTU:-1500}
CONF_FILE="${CONF_DIR}/startup${POD_ID}.conf"
EXEC_FILE="${CONF_DIR}/upfdpdk${POD_ID}.txt"

IFS=',' read -ra WK <<< "$WORKERS"
NW=${#WK[@]}
N3_IP=${N3_CIDR%/*}
N4_IP=${N4_CIDR%/*}

case "$RX_MODE" in
  polling|adaptive|interrupt) ;;
  *) echo "RX_MODE must be polling|adaptive|interrupt, got '$RX_MODE'" >&2; exit 2 ;;
esac
pmd_line=""
[[ "$PMD_MGMT" =~ ^(on|enable|yes|true)$ ]] && pmd_line="  pmd-mgmt monitor"

cat > "$CONF_FILE" <<EOF
unix {
  nodaemon
  log /tmp/vpp${POD_ID}.log
  full-coredump
  gid vpp
  cli-listen ${RUN_DIR}/cli${POD_ID}.sock
  exec ${EXEC_FILE}
}

statseg {
  socket-name ${RUN_DIR}/stats.sock
  # /sys/node/{clocks,vectors,calls}: per-worker busy fraction for the
  # useful-CPU / C0 fallback metric (upf_ctl_api.py)
  per-node-counters on
}

dpdk {
  dev default {
    num-rx-desc 2048
    num-tx-desc 2048
  }
  # N4 carries PFCP only: one queue, placed on a worker by VPP.
  dev ${PCI_N4} {
    name n4
    num-rx-queues 1
  }
  dev ${PCI_N6} {
    name n6
    num-rx-queues ${NW}
  }
  telemetry
${pmd_line}
  empty-polls 1
}

cpu {
  main-core ${MAIN_CORE}
  corelist-workers ${WORKERS}
}

api-segment {
  gid vpp
}

plugins {
  path /usr/local/lib/x86_64-linux-gnu/vpp_plugins
  plugin dpdk_plugin.so { enable }
  plugin gtpu_plugin.so { disable }
  plugin upf_plugin.so { enable }
}
EOF

{
  cat <<EOF
ip table add 1
ip6 table add 1
create tap id 3 host-if-name vpp-n3 hw-addr ${N3_MAC} num-rx-queues ${NW} rx-ring-size 1024 tx-ring-size 1024
set interface mtu ${N3_MTU} tap3
set interface ip table tap3 1
set interface ip address tap3 ${N3_CIDR}
set interface state tap3 up
set interface mtu 1500 n4
set interface ip table n4 0
set interface ip address n4 ${N4_CIDR}
set interface state n4 up
set interface mtu ${N6_MTU} n6
set interface ip table n6 1
set interface ip address n6 ${N6_CIDR}
set int promiscuous on n6
set interface state n6 up
ip route add 0.0.0.0/0 table 0 via ${N4_GW} n4
ip route add 0.0.0.0/0 table 1 via ${N6_GW} n6
EOF
  if [[ "$RX_MODE" != "polling" ]]; then
    for ifc in tap3 n4 n6; do echo "set interface rx-mode ${ifc} ${RX_MODE}"; done
  fi
  cat <<EOF
upf pfcp endpoint ip ${N4_IP} vrf 0
upf node-id fqdn ${NODE_ID}
upf nwi name access vrf 1
upf nwi name sgi vrf 1
upf specification release 16
upf gtpu endpoint ip ${N3_IP} nwi access teid 0x000004d2/1
EOF
} > "$EXEC_FILE"

echo "${RX_MODE}" > "$RUN_DIR/rx_mode"
echo "${PMD_MGMT}" > "$RUN_DIR/pmd_mgmt"
echo "generated $CONF_FILE and $EXEC_FILE (N3 tap3=${N3_CIDR} mac ${N3_MAC}, N4 ${PCI_N4}=${N4_CIDR}, N6 ${PCI_N6}=${N6_CIDR}, workers=${WORKERS}, rx-mode=${RX_MODE}, pmd-mgmt=${PMD_MGMT})"
