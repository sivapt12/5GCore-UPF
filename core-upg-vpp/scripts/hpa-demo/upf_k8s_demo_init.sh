#!/bin/bash
# Prepares simulated Multus interfaces (n3-net, n4-net, n6-net), Multus
# network-status annotation file, and ConnectX-7 mlx5 bifurcated sysfs/RDMA
# entries when running on a standard Kubernetes cluster without physical
# ConnectX-7 SR-IOV NICs, then execs the production upf_entrypoint.sh.
set -euo pipefail

POD_IP=${POD_IP:-10.244.0.10}
OCTET=$(( $(echo "$POD_IP" | awk -F. '{print ($3 * 13 + $4) % 200 + 20}') ))

N3_IP="192.168.72.${OCTET}"
N4_IP="192.168.70.${OCTET}"
N6_IP="192.168.73.${OCTET}"

# Create real Linux veth interfaces for n3-net, n4-net, n6-net so
# upf_entrypoint.sh flushes their IPs and wires real L2 forwarding
# (tc mirred or br-n3 bridge) between n3-net and VPP's vpp-n3 tap interface.
for pair in "n3-net:n3-peer:${N3_IP}/24" "n4-net:n4-peer:${N4_IP}/24" "n6-net:n6-peer:${N6_IP}/24"; do
  IFS=: read -r ifc peer cidr <<< "$pair"
  ip link show "$ifc" >/dev/null 2>&1 || ip link add "$ifc" type veth peer name "$peer"
  ip addr replace "$cidr" dev "$ifc"
  ip link set "$peer" up
  ip link set "$ifc" up
done

N3_MAC=$(cat /sys/class/net/n3-net/address)
N4_MAC=$(cat /sys/class/net/n4-net/address)
N6_MAC=$(cat /sys/class/net/n6-net/address)

mkdir -p /tmp/podinfo
cat > /tmp/podinfo/network-status <<EOF
[
  {"name": "upf/n3-macvlan", "interface": "n3-net", "ips": ["${N3_IP}"], "mac": "${N3_MAC}"},
  {"name": "upf/sriov-n4-net", "interface": "n4-net", "ips": ["${N4_IP}"], "mac": "${N4_MAC}"},
  {"name": "upf/sriov-n6-net", "interface": "n6-net", "ips": ["${N6_IP}"], "mac": "${N6_MAC}"}
]
EOF

# Simulated ConnectX-7 mlx5 bifurcated sysfs + RDMA uverbs layout
SYSFS=/tmp/upf-sim-sysfs
DEVFS=/tmp/upf-sim-dev
PCI_N4="0000:41:00.2"
PCI_N6="0000:41:01.2"

mkdir -p "${SYSFS}/bus/pci/drivers/mlx5_core" "${DEVFS}/infiniband"
for pair in "${PCI_N4}|mlx5_0" "${PCI_N6}|mlx5_1"; do
  pci=${pair%%|*}
  rdma=${pair#*|}
  mkdir -p "${SYSFS}/bus/pci/devices/${pci}/infiniband/${rdma}/ports/1/hw_counters"
  ln -sfn "${SYSFS}/bus/pci/drivers/mlx5_core" "${SYSFS}/bus/pci/devices/${pci}/driver"
  echo "0" > "${SYSFS}/bus/pci/devices/${pci}/infiniband/${rdma}/ports/1/hw_counters/out_of_buffer"
done
touch "${DEVFS}/infiniband/uverbs0" "${DEVFS}/infiniband/uverbs1"

export PCIDEVICE_OPENSHIFT_IO_MLX_VF_N4_DPDK="${PCI_N4}"
export PCIDEVICE_OPENSHIFT_IO_MLX_VF_N6_DPDK="${PCI_N6}"
export UPF_SYSFS_ROOT="${SYSFS}"
export UPF_DEV_ROOT="${DEVFS}"
export UPF_NETWORK_STATUS_FILE="/tmp/podinfo/network-status"
export UPF_CPUSET="${UPF_CPUSET:-0-2}"

exec /5gupf/scripts/k8s-lifecycle/upf_entrypoint.sh
