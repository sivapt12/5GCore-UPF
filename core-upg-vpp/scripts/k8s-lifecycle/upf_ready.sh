#!/bin/bash
# ============================================================
# upf_ready.sh
# Readiness gate for an HPA-managed UPF pod. Exits 0 only when the DPDK
# data plane can actually forward:
#   - not draining (preStop/control API sets $RUN_DIR/draining)
#   - VPP CLI socket answers (EAL init done, main thread up)
#   - n3 and n6 are DPDK interfaces (VF bound by the PMD) and admin/link up
#   - DPDK buffer pools (mempools) are populated
#   - all expected worker threads are running
#   - optionally: a PFCP association exists (UPF_READY_REQUIRE_PFCP=1)
# ============================================================
RUN_DIR=${UPF_RUN_DIR:-/run/vpp}
SOCK=${UPF_CLI_SOCK:-$RUN_DIR/cli${UPF_POD_ID:-}.sock}
VPPCTL="vppctl -s $SOCK"

fail() { echo "not ready: $*"; exit 1; }

[[ -f "$RUN_DIR/draining" ]] && fail "draining"
[[ -S "$SOCK" ]] || fail "no CLI socket $SOCK (EAL init in progress)"
timeout 3 $VPPCTL show version >/dev/null 2>&1 || fail "VPP CLI not answering"

hw=$(timeout 3 $VPPCTL show hardware-interfaces brief 2>/dev/null)
for ifc in n3 n6; do
  grep -qE "^${ifc}[[:space:]]" <<< "$hw" || fail "$ifc not created by DPDK plugin (VF not bound)"
done

ints=$(timeout 3 $VPPCTL show interface 2>/dev/null)
for ifc in n3 n6; do
  grep -qE "^${ifc}[[:space:]]+[0-9]+[[:space:]]+up" <<< "$ints" || fail "$ifc admin down"
done
for ifc in n3 n6; do
  [[ "$(awk -v i="$ifc" '$1 == i {print $3}' <<< "$hw")" == "up" ]] || fail "$ifc link down"
done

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
