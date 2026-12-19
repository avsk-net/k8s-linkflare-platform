#!/usr/bin/env bash
# drills.sh rollout|drain|drain-primary|oom|readiness|dns
# Every drill runs k6 traffic through the Gateway while the failure happens, then prints what the
# client saw. A drill passes only when the observed behaviour matches the stated expectation.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
RATE="${RATE:-40}"
K6_OUT="${ROOT}/.lab/k6-drill.txt"
mkdir -p "${ROOT}/.lab"
verdict() { if [[ "$1" == ok ]]; then printf '\n\033[1;32mDRILL PASSED\033[0m %s\n' "$2"; else printf '\n\033[1;31mDRILL FAILED\033[0m %s\n' "$2"; exit 1; fi; }
ready_count() { kubectl -n "${NS}" get deploy linkflare -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true; }

start_load() {  # start_load <seconds>
  "${ROOT}/scripts/load.sh" "${RATE}" "$1s" > "${K6_OUT}" 2>&1 &
  K6_PID=$!
  sleep 6   # let k6 finish setup and reach steady state
}
finish_load() {  # returns k6's exit code (0 = every threshold held, i.e. zero failed requests)
  local rc=0; wait "${K6_PID}" || rc=$?
  grep -E 'checks_(succeeded|failed)|http_req_failed|http_req_duration|http_reqs|THRESHOLDS|✓|✗' "${K6_OUT}" | sed 's/^/   k6: /' || true
  return "${rc}"
}
total_reqs() { grep -oE 'http_reqs[^0-9]*[0-9]+' "${K6_OUT}" | grep -oE '[0-9]+$' | head -1; }

drill_rollout() {
  log "DRILL rollout: replace every API pod while ${RATE} req/s flow. Expectation: 0 failed requests."
  start_load 60
  kubectl -n "${NS}" rollout restart deploy/linkflare >/dev/null
  kubectl -n "${NS}" rollout status deploy/linkflare --timeout=120s
  if finish_load; then verdict ok "rolling update under load: zero failed requests out of $(total_reqs) (maxUnavailable=0 + readiness gating; a preStop=0 control run also had zero errors at this rate)"
  else verdict fail "requests failed during the rolling update"; fi
}

rebalance() {  # start each drain from a spread-out state: the scheduler never moves running pods by itself
  kubectl -n "${NS}" rollout restart deploy/linkflare >/dev/null
  kubectl -n "${NS}" rollout status deploy/linkflare --timeout=180s >/dev/null
  kubectl -n "${NS}" wait --for=condition=Ready cluster/linkflare-pg --timeout=240s >/dev/null
}
pg_primary_node() {
  kubectl -n "${NS}" get pod "$(kubectl -n "${NS}" get cluster linkflare-pg -o jsonpath='{.status.currentPrimary}')" -o jsonpath='{.spec.nodeName}'
}
failed_requests() { grep -oE 'http_req_failed[^0-9]*[0-9.]+% +[0-9]+ out of' "${K6_OUT}" | grep -oE '[0-9]+ out of' | grep -oE '^[0-9]+' | head -1; }

# drain_node <node> : drain under load, sample the lowest ready count, uncordon. Sets MIN_READY and K6_RC.
drain_node() {
  local node="$1"
  start_load 75
  ( min=99; while kill -0 "${K6_PID}" 2>/dev/null; do c="$(ready_count)"; c="${c:-0}"; [[ "${c}" -lt "${min}" ]] && min="${c}"; echo "${min}" > "${ROOT}/.lab/min-ready"; sleep 1; done ) &
  SAMPLER=$!
  kubectl drain "${node}" --ignore-daemonsets --delete-emptydir-data --timeout=150s 2>&1 | grep -E 'evicted|drained|error|Cannot' | sed 's/^/   drain: /' | tail -8 || true
  K6_RC=0; finish_load || K6_RC=$?
  kill "${SAMPLER}" 2>/dev/null || true
  kubectl uncordon "${node}" >/dev/null
  MIN_READY="$(cat "${ROOT}/.lab/min-ready" 2>/dev/null || echo 0)"
  echo "   lowest ready API replica count seen during the drain: ${MIN_READY} (PDB minAvailable=2)"
  kubectl -n "${NS}" wait --for=condition=Ready cluster/linkflare-pg --timeout=240s >/dev/null 2>&1 || true
}

drill_drain() {
  rebalance
  local primary_node node; primary_node="$(pg_primary_node)"
  node="$(kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o name | sed 's#node/##' | grep -vx "${primary_node}" | head -1)"
  log "DRILL drain: drain ${node} (hosts no Postgres primary) while ${RATE} req/s flow. Expectation: PDB keeps >= 2 ready, 0 failed requests."
  drain_node "${node}"
  if [[ "${K6_RC}" -eq 0 && "${MIN_READY}" -ge 2 ]]; then verdict ok "node drained, PDB held, zero failed requests out of $(total_reqs)"
  else verdict fail "drain impacted traffic (k6 rc=${K6_RC}, min ready=${MIN_READY})"; fi
}

drill_drain_primary() {
  rebalance
  local node; node="$(pg_primary_node)"
  log "DRILL drain-primary: drain ${node}, the node running the Postgres primary, while ${RATE} req/s flow."
  echo "   Expectation: CloudNativePG fails over to the replica. Cache hits keep working; requests that need the database"
  echo "   may fail for a few seconds. Pass = under 1% failed requests, PDB held, cluster healthy again afterwards."
  drain_node "${node}"
  local failed total; failed="$(failed_requests)"; failed="${failed:-0}"; total="$(total_reqs)"
  echo "   failed requests: ${failed} of ${total}; new primary: $(kubectl -n "${NS}" get cluster linkflare-pg -o jsonpath='{.status.currentPrimary}')"
  if [[ "${MIN_READY}" -ge 2 && "$((failed * 100))" -lt "${total}" ]]; then verdict ok "primary failover under load cost ${failed} of ${total} requests (<1%)"
  else verdict fail "primary failover too disruptive (${failed} of ${total} failed, min ready ${MIN_READY})"; fi
}

drill_oom() {
  log "DRILL oom: ship a release with a 24Mi memory limit (the app needs more). Expectation: new pods are OOMKilled, the rollout stalls, old pods keep serving."
  local good_rev; good_rev="$(helm status linkflare -n "${NS}" -o json | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])')"
  start_load 70
  helm upgrade linkflare "${ROOT}/charts/linkflare" -n "${NS}" --reuse-values --set resources.limits.memory=24Mi --set resources.requests.memory=16Mi >/dev/null
  sleep 35
  kubectl -n "${NS}" get pods -l app.kubernetes.io/component=api -o wide | sed 's/^/   /'
  local reason; reason="$(kubectl -n "${NS}" get pods -l app.kubernetes.io/component=api -o jsonpath='{range .items[*]}{.status.containerStatuses[0].lastState.terminated.reason}{"\n"}{end}' | grep -c OOMKilled || true)"
  echo "   pods whose last termination reason is OOMKilled: ${reason}"
  echo "   ready replicas while the bad release is stuck: $(ready_count)"
  helm rollback linkflare "${good_rev}" -n "${NS}" --wait --timeout 3m >/dev/null
  local rc=0; finish_load || rc=$?
  if [[ "${rc}" -eq 0 && "${reason}" -ge 1 ]]; then verdict ok "OOM release never took traffic; helm rollback restored it; zero failed requests"
  else verdict fail "OOM drill (k6 rc=${rc}, OOMKilled pods=${reason})"; fi
}

drill_readiness() {
  log "DRILL readiness: ship a release whose readiness probe points at a missing path. Expectation: new pods never become Ready, old pods keep serving, rollout reports failure."
  start_load 70
  kubectl -n "${NS}" patch deploy linkflare --type json \
    -p '[{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/path","value":"/does-not-exist"}]' >/dev/null
  if kubectl -n "${NS}" rollout status deploy/linkflare --timeout=60s >/dev/null 2>&1; then echo "   rollout unexpectedly succeeded"; fi
  kubectl -n "${NS}" get pods -l app.kubernetes.io/component=api | sed 's/^/   /'
  local ready; ready="$(ready_count)"; echo "   ready replicas with the broken release stuck: ${ready:-0}"
  kubectl -n "${NS}" rollout undo deploy/linkflare >/dev/null
  kubectl -n "${NS}" rollout status deploy/linkflare --timeout=120s >/dev/null
  local rc=0; finish_load || rc=$?
  if [[ "${rc}" -eq 0 && "${ready:-0}" -ge 3 ]]; then verdict ok "broken readiness blocked the rollout and never cost capacity; zero failed requests"
  else verdict fail "readiness drill (k6 rc=${rc}, ready=${ready:-0})"; fi
}

drill_dns() {
  log "DRILL dns: scale CoreDNS to 0 for 40 s while traffic flows, and kill one API pod during the outage."
  echo "   Expectation: the replacement pod cannot resolve the database and stays NotReady (never gets traffic);"
  echo "   the surviving pods keep their database connections, so clients see 0 failed requests."
  local replicas; replicas="$(kubectl -n kube-system get deploy coredns -o jsonpath='{.spec.replicas}')"
  start_load 70
  kubectl -n kube-system scale deploy/coredns --replicas=0 >/dev/null
  kubectl -n kube-system wait --for=delete pod -l k8s-app=kube-dns --timeout=60s >/dev/null 2>&1 || true
  local victim; victim="$(kubectl -n "${NS}" get pods -l app.kubernetes.io/component=api -o name | head -1)"
  kubectl -n "${NS}" delete "${victim}" --wait=false >/dev/null
  echo "   CoreDNS is down; deleted ${victim}"
  sleep 35
  local during; during="$(ready_count)"; during="${during:-0}"
  kubectl -n "${NS}" get pods -l app.kubernetes.io/component=api --no-headers | sed 's/^/   /'
  echo "   ready API replicas at the end of the outage: ${during} of 3 (the replacement is stuck NotReady)"
  kubectl -n kube-system scale deploy/coredns --replicas="${replicas}" >/dev/null
  kubectl -n kube-system rollout status deploy/coredns --timeout=90s >/dev/null
  kubectl -n "${NS}" rollout status deploy/linkflare --timeout=120s >/dev/null
  echo "   after DNS recovered: $(ready_count) ready"
  local rc=0; finish_load || rc=$?
  if [[ "${rc}" -eq 0 && "${during}" -le 2 ]]; then verdict ok "DNS outage was real (replacement stayed NotReady) and clients saw zero failed requests"
  else verdict fail "DNS drill (k6 rc=${rc}, ready during outage=${during}; expected <= 2 to prove the outage took effect)"; fi
}

case "${1:-}" in
  rollout) drill_rollout ;; drain) drill_drain ;; drain-primary) drill_drain_primary ;; oom) drill_oom ;; readiness) drill_readiness ;; dns) drill_dns ;;
  *) echo "usage: $0 rollout|drain|drain-primary|oom|readiness|dns"; exit 2 ;;
esac
