#!/bin/bash
# Main lcore + 1 forwarding lcore, both allowed to float over the CPUs the
# container's cpuset permits (no static CPU manager in kind).
# --no-huge/--no-pci/net_null(no-rx=1): runs unprivileged, receives nothing.
set -euo pipefail
CPUS=$(cat /sys/fs/cgroup/cpuset.cpus.effective 2>/dev/null || echo "0-$(($(nproc) - 1))")
exec dpdk-testpmd \
  --lcores "0@(${CPUS}),1@(${CPUS})" \
  --no-huge -m 256 --no-pci --no-shconf \
  --vdev=net_null0,no-rx=1 \
  -- --forward-mode=rxonly --total-num-mbufs 2048 --stats-period "${STATS_PERIOD:-30}"
