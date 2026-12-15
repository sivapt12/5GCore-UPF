#!/bin/bash
# Upstream deregistration hook, run by upf_ctl_api.py with "drain" or
# "undrain". Readiness already returns 503 once draining, which removes the
# pod from any health-checked L4 LB / EndpointSlice consumer. For other
# steering layers set one or both commands, e.g.:
#   UPF_BGP_WITHDRAW_CMD='vtysh -c "conf t" -c "router bgp 65001" -c "address-family ipv4 unicast" -c "no network 192.168.72.201/32"'
#   UPF_BGP_ANNOUNCE_CMD='vtysh -c "conf t" -c "router bgp 65001" -c "address-family ipv4 unicast" -c "network 192.168.72.201/32"'
#   UPF_NRF_DRAIN_CMD='/5gupf/scripts/k8s-lifecycle/nrf_set_status.sh SUSPENDED'
# Only withdraw prefixes that attract NEW sessions; routes still used by
# in-flight sessions (per-replica N3 address, UE pool on N6) must stay up
# until the drain completes or packets of existing sessions are dropped.
case "$1" in
  drain)
    [[ -n "${UPF_BGP_WITHDRAW_CMD:-}" ]] && bash -c "$UPF_BGP_WITHDRAW_CMD"
    [[ -n "${UPF_NRF_DRAIN_CMD:-}" ]] && bash -c "$UPF_NRF_DRAIN_CMD"
    ;;
  undrain)
    [[ -n "${UPF_BGP_ANNOUNCE_CMD:-}" ]] && bash -c "$UPF_BGP_ANNOUNCE_CMD"
    ;;
esac
exit 0
