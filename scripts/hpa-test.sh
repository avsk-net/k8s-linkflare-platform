#!/usr/bin/env bash
# Push more traffic than 3 pods should carry (> 40 req/s per pod) and watch the HPA add replicas, then remove them.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
RATE="${1:-200}"
mkdir -p "${ROOT}/.lab"
log "k6 at ${RATE} req/s for 150 s; target is 40 req/s per pod, so the HPA should scale out"
"${ROOT}/scripts/load.sh" "${RATE}" 150s > "${ROOT}/.lab/k6-hpa.txt" 2>&1 &
K6=$!
for t in $(seq 0 15 150); do
  printf 't=%3ss  replicas=%s  hpa: %s\n' "${t}" "$(kubectl -n "${NS}" get deploy linkflare -o jsonpath='{.status.readyReplicas}')" \
    "$(kubectl -n "${NS}" get hpa linkflare --no-headers | awk '{print $3,$4,$5,$6,$7}')"
  sleep 15
done
wait "${K6}" || true
grep -E 'http_req_failed\.|http_reqs\.' "${ROOT}/.lab/k6-hpa.txt" | sed 's/^ *//'
