#!/bin/bash
# ============================================================
# upf_ready.sh
# Readiness gate for an HPA-managed UPF pod. Exits 0 only when the data
# plane can actually forward:
#   - not draining (preStop/control API sets $RUN_DIR/draining)
#   - VPP CLI socket answers (EAL init done, main thread up)
#   - N4/N6: ConnectX-7 VFs still on mlx5_core with their RDMA device,
#     created by the DPDK mlx5 PMD, admin and link up
#   - N3: tap3 exists, admin/link up, owns the replica's N3 address, and
#     the n3-net <-> vpp-n3 tc wiring is in place
#   - DPDK buffer pools (mempools) are populated
#   - all expected worker threads are running
#   - optionally: a PFCP association exists (UPF_READY_REQUIRE_PFCP=1)
# ============================================================
RUN_DIR=${UPF_RUN_DIR:-/run/vpp}
SYSFS_ROOT=${UPF_SYSFS_ROOT:-/sys}
SOCK=${UPF_CLI_SOCK:-$RUN_DIR/cli${UPF_POD_ID:-}.sock}
VPPCTL="vppctl -s $SOCK"
N3_IF=${UPF_N3_IF:-n3-net}

fail() { echo "not ready: $*"; exit 1; }

[[ -f "$RUN_DIR/draining" ]] && fail "draining"
[[ -S "$SOCK" ]] || fail "no CLI socket $SOCK (EAL init in progress)"
timeout 3 $VPPCTL show version >/dev/null 2>&1 || fail "VPP CLI not answering"

for f in vf_n4 vf_n6; do
  read -r pci _ rdma < "$RUN_DIR/$f" 2>/dev/null || fail "$RUN_DIR/$f missing"
  [[ "$(basename "$(readlink -f "${SYSFS_ROOT}/bus/pci/devices/$pci/driver")")" == "mlx5_core" ]] || fail "$pci not on mlx5_core"
  [[ -e "${SYSFS_ROOT}/bus/pci/devices/$pci/infiniband/$rdma" ]] || fail "$pci lost RDMA device $rdma"
done

hw=$(timeout 3 $VPPCTL show hardware-interfaces brief 2>/dev/null)
for ifc in n4 n6 tap3; do
  grep -qE "^${ifc}[[:space:]]" <<< "$hw" || fail "$ifc not created (n4/n6: mlx5 PMD probe failed; tap3: create tap failed)"
done

ints=$(timeout 3 $VPPCTL show interface 2>/dev/null)
for ifc in n4 n6 tap3; do
  grep -qE "^${ifc}[[:space:]]+[0-9]+[[:space:]]+up" <<< "$ints" || fail "$ifc admin down"
  [[ "$(awk -v i="$ifc" '$1 == i {print $3}' <<< "$hw")" == "up" ]] || fail "$ifc link down"
done

read -r n3_cidr _ < "$RUN_DIR/n3" 2>/dev/null || fail "$RUN_DIR/n3 missing"
timeout 3 $VPPCTL show interface address tap3 2>/dev/null | grep -qF "$n3_cidr" || fail "tap3 has no N3 address $n3_cidr"
[[ -f "$RUN_DIR/n3_wired" ]] || fail "n3-net <-> vpp-n3 not wired yet"
n3_wire_mode=$(cat "$RUN_DIR/n3_wired" 2>/dev/null || echo "tc")
if [[ "$n3_wire_mode" == "bridge" ]]; then
  ip link show master br-n3 2>/dev/null | grep -q "$N3_IF" || fail "$N3_IF not enslaved to br-n3"
  ip link show master br-n3 2>/dev/null | grep -q "vpp-n3" || fail "vpp-n3 not enslaved to br-n3"
else
  tc filter show dev "$N3_IF" ingress 2>/dev/null | grep -q "redirect" || fail "tc redirect on $N3_IF missing"
  tc filter show dev vpp-n3 ingress 2>/dev/null | grep -q "redirect" || fail "tc redirect on vpp-n3 missing"
fi
[[ "$(cat "/sys/class/net/$N3_IF/operstate" 2>/dev/null)" =~ ^(up|unknown)$ ]] || fail "$N3_IF down"

bufs=$(timeout 3 $VPPCTL show buffers 2>/dev/null | awk 'NR>1 && $0 ~ /default-numa/ {print $6}' | head -1)
[[ -n "$bufs" && "$bufs" != "0" ]] || fail "buffer pool (mempool) not populated"

expected=$(cat "$RUN_DIR/expected_workers" 2>/dev/null || echo 0)
workers=$(timeout 3 $VPPCTL show threads 2>/dev/null | grep -c "vpp_wk_")
(( workers >= expected )) || fail "workers $workers/$expected"

if [[ "${UPF_READY_REQUIRE_PFCP:-0}" == "1" ]]; then
  timeout 3 $VPPCTL show upf association 2>/dev/null | grep -qi "node" || fail "no PFCP association"
fi

echo "ready"
exit 0
