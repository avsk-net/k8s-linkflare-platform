# k8s-linkflare-platform

[![ci](https://github.com/avsk-net/k8s-linkflare-platform/actions/workflows/ci.yml/badge.svg)](https://github.com/avsk-net/k8s-linkflare-platform/actions/workflows/ci.yml)

A small Kubernetes platform on a local 3-node [kind](https://kind.sigs.k8s.io/) cluster, and a Helm chart that runs a URL
shortener (FastAPI + Redis + Postgres) on it the way production would: probes, resource requests taken from measurements,
a PodDisruptionBudget, topology spread, default-deny network policies, TLS through the Gateway API, and autoscaling on a
custom metric. The app is a vehicle. The point is the failure drills: each one is a command, it states what it expects,
and it fails if the expectation is not met.

## What it shows

| Claim | Evidence (all reproducible with `make`) |
|---|---|
| A rolling update loses no requests | `make rollout-test`: every pod replaced under 40 req/s, 0 failed of 2,421 |
| A bad release cannot take the service down | `make drill-oom` and `make drill-readiness`: new pods never become Ready, old pods keep serving, 0 failed requests |
| A node can be drained safely | `make drill-drain`: 0 failed of 3,021, never fewer than 2 ready pods (PDB) |
| A database failover costs seconds, not the service | `make drill-drain-primary`: 4 failed of 2,970 (3 redirects, 1 create) while the primary fails over |
| DNS can fail without a client-visible outage | `make drill-dns`: CoreDNS down 35 s, a replacement pod stuck NotReady, 0 failed requests |
| Autoscaling follows traffic, not just CPU | `make hpa-test`: 200 req/s, replicas 3 to 5 on requests per second, 0 failed of 30,021 |
| Network policy is enforced, not assumed | `make smoke`: a pod in another namespace times out reaching the API; a control pod proves it could run |
| TLS is real | `make smoke`: HTTPS verified against the cert-manager CA; HTTP redirects to HTTPS |

Details and the full table: [docs/measurements.md](docs/measurements.md). Numbers come from one laptop and show relative
behaviour, not capacity.

## What is in the cluster

| Layer | Component | Why |
|---|---|---|
| CNI | Cilium 1.20 | enforces NetworkPolicy (kind's default CNI does not) |
| Ingress | Envoy Gateway 1.10 (Gateway API) | typed redirect and timeouts, platform/app role split |
| TLS | cert-manager 1.22, private CA | real issuance and rotation without public DNS |
| Database | CloudNativePG 1.31, 2 instances | operator-managed primary and replica with automatic failover |
| Autoscaling | metrics-server, Prometheus, prometheus-adapter | HPA on CPU and on requests per second |
| App | `charts/linkflare` | Helm chart whose `values.schema.json` rejects unsafe values |

Chart: 3 API replicas with `maxUnavailable: 0`, startup/liveness/readiness probes (readiness follows the database, liveness
does not), spread across zone and node, PDB `minAvailable: 2`, non-root read-only containers, default-deny NetworkPolicies
with one rule per flow, an `HTTPRoute` with a retry policy, a `helm test` pod. Platform objects (issuer, Gateway) are plain
manifests with Kustomize `dev` and `prod` overlays; `values-prod.yaml` renders and lints but is not applied (no capacity).

## Quick start

```bash
# prerequisites: docker, kind, kubectl, helm, python3, make
# Linux only, once per boot: kubelet needs more inotify instances for 3 nodes
sudo sysctl -w fs.inotify.max_user_instances=1024 fs.inotify.max_user_watches=524288

make up       # cluster, platform and app; about 20 minutes the first time (image pulls)
make smoke    # 10 checks: TLS, routing, network policy, helm test, HPA
make drills   # every failure drill under load (about 15 minutes)
make down
```

The cluster uses its own kubeconfig in `.lab/`; your `~/.kube/config` and other clusters are not touched. It publishes
`localhost:28443` (HTTPS) and `localhost:28080` (HTTP). Needs about 12 GB of disk and 6 GB of RAM.
Step-by-step review guide: [docs/local-review.md](docs/local-review.md).

## Bugs the tests found while building it

These are in the git history and the ADRs because they are the useful part:

- Default-deny blocked the Postgres operator's access to the Kubernetes API, and a plain `ipBlock` rule cannot allow it under
  Cilium. Fixed with a `CiliumNetworkPolicy` on the `kube-apiserver` entity.
- A pod that started before its database never recovered (psycopg closes the pool when the first wait times out). The pool
  now connects in the background; a unit test covers it.
- Draining the node that published the Gateway port cut all traffic. Envoy now runs as a DaemonSet with
  `externalTrafficPolicy: Local` ([ADR 0001](docs/adr/0001-gateway-api-instead-of-ingress.md)).
- `kubeconform` found a duplicate label key in the pod template that the API server had silently accepted.
- A negative control showed the zero-error rollout does not depend on the `preStop` delay at this load, so the README does
  not claim it does.

## Limits (see [ADR 0003](docs/adr/0003-lab-limits-and-what-is-not-real.md))

Private CA, not ACME. Fake zones on one machine. Node-pinned local storage. k6 runs on the same host as the cluster. The root
cause of the NodePort forwarding problem is not explained, only worked around. Postgres has no synchronous replication, so a
primary failure can lose the last transactions (CloudNativePG warns about this at install).

## Layout

```
app/          FastAPI service, Dockerfile, unit tests
charts/       linkflare Helm chart, values.schema.json, dev/prod values
platform/     Gateway, issuer, Envoy settings (Kustomize base + dev/prod overlays), component values
kind/         3-node cluster config
scripts/      up, deploy, smoke, drills, measure, hpa-test, load
tests/        k6 scenario
docs/         ADRs, runbooks, measurements, local review guide
```
