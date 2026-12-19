# Review this project locally, step by step

About 45 minutes the first time (most of it is `make up` downloading images). Run everything from the repository root.
You need about 12 GB of free disk and 6 GB of free RAM.

## 0. Prerequisites
```bash
docker ps >/dev/null && echo "docker ok"
kind version && kubectl version --client | head -1 && helm version --short
python3 --version                  # 3.10+
# Linux only, once per boot: kubelet needs more inotify instances for 3 nodes
sudo sysctl -w fs.inotify.max_user_instances=1024 fs.inotify.max_user_watches=524288
```
Ports 28443 and 28080 on localhost must be free (`ss -ltn | grep -E '28443|28080'` prints nothing).

## 1. Fast checks, no cluster (2 minutes)
```bash
python3 -m venv .venv && .venv/bin/pip install -r app/requirements-dev.txt
make test      # 7 unit tests for the app
make lint      # helm lint (dev and prod values), kubeconform on every rendered object, yamllint, shellcheck
```
Try breaking the chart on purpose: `helm lint charts/linkflare --set image.tag=latest` and
`helm lint charts/linkflare --set rollout.maxUnavailable=1` are both rejected by `values.schema.json`.

## 2. Read in this order (15 minutes)
1. `charts/linkflare/templates/deployment.yaml` - probes, rollout strategy, spread, security context.
2. `charts/linkflare/templates/networkpolicy.yaml` - default deny, then one rule per flow.
3. `platform/base/gateway.yaml` - GatewayClass, EnvoyProxy, Gateway, certificate.
4. `scripts/drills.sh` - what each failure drill asserts.
5. `docs/adr/` and `docs/measurements.md` - the decisions and the numbers behind them.

## 3. Build the cluster (about 20 minutes)
```bash
make up
export KUBECONFIG=$PWD/.lab/kubeconfig     # this project's own kubeconfig; ~/.kube/config is untouched
kubectl get nodes
kubectl get pods -A
```

## 4. Check it works
```bash
make smoke
```
Expect 10 PASS lines: rollout, Postgres healthy, spread, HTTPS verified against the cert-manager CA, HTTP redirect,
create + redirect round trip, network-policy control and block, helm test, HPA.

By hand:
```bash
kubectl -n cert-manager get secret linkflare-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > .lab/ca.crt
curl --cacert .lab/ca.crt --resolve linkflare.test:28443:127.0.0.1 https://linkflare.test:28443/readyz
kubectl -n linkflare get pods -o wide                       # API pods on both workers, Postgres primary + replica
kubectl -n linkflare get cluster linkflare-pg               # CloudNativePG: primary and replica
kubectl -n linkflare get netpol,ciliumnetworkpolicy
kubectl -n linkflare get hpa
```

## 5. Failure drills (about 20 minutes together)
```bash
make rollout-test       # replace every pod under load: 0 failed requests
make drill-readiness    # broken readiness probe: rollout stalls, old pods keep serving
make drill-oom          # 24Mi memory limit: OOMKilled, rollback restores
make drill-dns          # CoreDNS down: replacement pod stuck NotReady, no client errors
make drill-drain        # drain a worker: PDB holds, 0 failed requests
make drill-drain-primary # drain the Postgres primary's worker: failover, under 1% failed
make hpa-test           # 200 req/s: replicas go 3 -> 5 on requests per second
```
Each prints what it expects and ends with `DRILL PASSED` or `DRILL FAILED`.

## 6. Clean up
```bash
make down                                  # deletes the cluster and .lab/
docker image rm linkflare:local grafana/k6:1.1.0   # optional
```

## Troubleshooting
| Symptom | Fix |
|---|---|
| kind create fails with `too many open files` | raise the inotify limits (step 0) |
| `port is already allocated` on 28443/28080 | another cluster uses it; change the ports in `kind/kind-config.yaml`, `tests/load.js`, `scripts/smoke.sh` and the redirect in `charts/linkflare/templates/httproute.yaml` |
| `make up` times out on Cilium | slow image pulls; run `make up` again, every step is safe to repeat |
| `Progress deadline exceeded` right after `make up` | the app started before Postgres finished bootstrapping; wait a minute and run `make smoke` |
