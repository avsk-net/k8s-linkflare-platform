#!/usr/bin/env bash
# Measure what the pods actually use under a fixed load, so requests are numbers and not guesses.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
RATE="${1:-60}"
mkdir -p "${ROOT}/.lab"
log "fixed ${RATE} req/s for 90 s; sampling kubectl top every 15 s from second 30"
kubectl -n "${NS}" patch hpa linkflare --type merge -p '{"spec":{"minReplicas":3,"maxReplicas":3}}' >/dev/null
"${ROOT}/scripts/load.sh" "${RATE}" 90s > "${ROOT}/.lab/k6-measure.txt" 2>&1 &
K6=$!
sleep 30
for i in 1 2 3 4; do
  echo "--- sample ${i}"; kubectl -n "${NS}" top pods --no-headers; sleep 15
done | tee "${ROOT}/.lab/measure.txt"
wait "${K6}" || true
kubectl -n "${NS}" patch hpa linkflare --type merge -p '{"spec":{"minReplicas":3,"maxReplicas":6}}' >/dev/null
grep -E 'http_req_duration|http_reqs' "${ROOT}/.lab/k6-measure.txt" || true
echo "Peak per-pod values (api pods):"
grep -E '^linkflare-[a-z0-9]+-[a-z0-9]+ ' "${ROOT}/.lab/measure.txt" | grep -v -E 'redis|pg' | \
  awk '{c=$2+0; m=$3+0; if(c>mc)mc=c; if(m>mm)mm=m} END {printf "  cpu %dm  memory %dMi\n", mc, mm}'
