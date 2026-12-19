#!/bin/bash
# ============================================================
# upf_prestop_drain.sh
# preStop hook: ask the UPF control API (on eth0) to drain and block until
# PFCP sessions are gone or UPF_DRAIN_TIMEOUT expires. Kubernetes sends
# SIGTERM only after this returns, so VPP workers keep polling meanwhile.
# Keep UPF_DRAIN_TIMEOUT < terminationGracePeriodSeconds.
# ============================================================
RUN_DIR=${UPF_RUN_DIR:-/run/vpp}
TIMEOUT=${UPF_DRAIN_TIMEOUT:-600}
CTL="http://${POD_IP:-127.0.0.1}:${UPF_CTL_PORT:-8080}"

echo "$(date -u '+%F %T') preStop: POST $CTL/drain (timeout ${TIMEOUT}s)"
if ! curl -fsS -m $((TIMEOUT + 15)) -X POST "$CTL/drain?wait=true&timeout=${TIMEOUT}"; then
  # Control API unreachable: degrade to flag file + local session polling.
  touch "$RUN_DIR/draining"
  end=$((SECONDS + TIMEOUT))
  while (( SECONDS < end )); do
    n=$(vppctl -s "$RUN_DIR/cli${UPF_POD_ID:-}.sock" show upf session 2>/dev/null | grep -c "${UPF_SESSION_REGEX:-CP F-SEID}" || true)
    (( n == 0 )) && break
    sleep 5
  done
fi
touch "$RUN_DIR/drained"
echo "$(date -u '+%F %T') preStop: drain finished"
exit 0
