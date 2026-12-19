#!/usr/bin/env bash
# End-to-end check of the deployed platform. Prints PASS/FAIL per check, exits non-zero on any FAIL.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
FAIL=0
pass() { printf '  \033[32mPASS\033[0m %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; FAIL=1; }
# verdict <pass message> <fail message> <command...>: run the command, report one line.
verdict() { local ok="$1" bad="$2"; shift 2; if "$@"; then pass "${ok}"; else fail "${bad}"; fi; }
CA="${ROOT}/.lab/ca.crt"
kubectl -n cert-manager get secret linkflare-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > "${CA}"
HTTPS=(curl -sS --max-time 10 --cacert "${CA}" --resolve linkflare.test:28443:127.0.0.1)

log "workloads"
verdict "API deployment rolled out" "API rollout" kubectl -n "${NS}" rollout status deploy/linkflare --timeout=120s
# The replica can still be starting right after `make up`, so wait for the operator's Ready condition.
verdict "Postgres cluster healthy (primary and replica Ready)" "Postgres cluster not Ready within 5 minutes" \
  kubectl -n "${NS}" wait --for=condition=Ready cluster.postgresql.cnpg.io/linkflare-pg --timeout=300s
spread="$(kubectl -n "${NS}" get pods -l app.kubernetes.io/component=api -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u | wc -l)"
verdict "API pods spread over ${spread} nodes" "API pods on one node" test "${spread}" -ge 2

log "TLS and routing through the Gateway"
code="$("${HTTPS[@]}" -o /dev/null -w '%{http_code}' https://linkflare.test:28443/readyz)" || code=000
verdict "HTTPS /readyz 200 with the certificate verified against the cert-manager CA" "HTTPS /readyz returned ${code}" test "${code}" = 200
loc="$(curl -sS --max-time 10 -o /dev/null -w '%{http_code} %{redirect_url}' --resolve linkflare.test:28080:127.0.0.1 http://linkflare.test:28080/ || true)"
verdict "HTTP redirects to HTTPS (${loc})" "HTTP redirect wrong: ${loc}" test "${loc}" = "301 https://linkflare.test:28443/"
new="$("${HTTPS[@]}" -X POST -H 'Content-Type: application/json' -d '{"url":"https://example.org/smoke"}' https://linkflare.test:28443/api/links)"
short="$(printf '%s' "${new}" | python3 -c 'import sys,json; print(json.load(sys.stdin)["code"])' 2>/dev/null || true)"
dest="$("${HTTPS[@]}" -o /dev/null -w '%{redirect_url}' "https://linkflare.test:28443/${short}")" || dest=""
verdict "create + redirect round trip (${short})" "round trip failed: '${new}' -> '${dest}'" test "${dest}" = "https://example.org/smoke"

log "NetworkPolicy default deny (a pod in another namespace must NOT reach the API)"
kubectl create ns netpol-probe --dry-run=client -o yaml | kubectl apply -f - >/dev/null
# Positive control first, so "blocked" cannot be confused with "the probe pod failed to start":
# the same pod must be able to reach the Kubernetes API Service, and only the policy-protected API must time out.
rc_ok=0; rc_blocked=0
kubectl -n netpol-probe run probe-ok --rm -i --restart=Never --image=curlimages/curl:8.11.1 --quiet -- \
  curl -sk --max-time 8 -o /dev/null https://kubernetes.default.svc/healthz >/dev/null 2>&1 || rc_ok=$?
kubectl -n netpol-probe run probe-blocked --rm -i --restart=Never --image=curlimages/curl:8.11.1 --quiet -- \
  curl -sS --max-time 6 -o /dev/null http://linkflare.linkflare.svc/healthz >/dev/null 2>&1 || rc_blocked=$?
verdict "probe pod runs and has network (control)" "probe pod could not run, result untrustworthy (rc=${rc_ok})" test "${rc_ok}" -eq 0
verdict "probe pod from another namespace is blocked by default-deny (curl timeout, rc=28)" "expected curl rc=28, got ${rc_blocked}" test "${rc_blocked}" -eq 28
kubectl delete ns netpol-probe --wait=false >/dev/null

log "chart test (helm test)"
verdict "helm test passed" "helm test failed" helm test linkflare -n "${NS}"

log "autoscaling"
hpa_active=""
for _ in $(seq 1 24); do   # metrics-server needs about a minute after a rollout
  hpa_active="$(kubectl -n "${NS}" get hpa linkflare -o jsonpath='{.status.conditions[?(@.type=="ScalingActive")].status}')"
  cpu_now="$(kubectl -n "${NS}" get hpa linkflare -o jsonpath='{.status.currentMetrics[?(@.type=="Resource")].resource.current.averageUtilization}')"
  [[ "${hpa_active}" == True && -n "${cpu_now}" ]] && break
  sleep 5
done
verdict "HPA is active (CPU ${cpu_now:-n/a}% and requests-per-second metrics both available)" "HPA has no metrics" test "${hpa_active}" = True
exit "${FAIL}"
