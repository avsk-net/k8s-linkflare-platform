# Measurements

Everything below was measured on one laptop (8 cores, kind with 3 nodes). The numbers show relative behaviour, not capacity.
Reproduce with the make targets in the first column.

## Resource usage (`make measure`)

3 API replicas, 60 req/s through the Gateway for 90 s (20 req/s per pod; 95% redirects, 5% creates), `kubectl top` every 15 s.

| Pod | CPU | Memory | Request set in the chart | Limit |
|---|---|---|---|---|
| API (each) | 20 to 23m | 55 to 58 MiB | 100m / 96Mi | 192Mi |
| Redis | 10 to 13m | 5 to 7 MiB | 20m / 32Mi | 96Mi |
| Postgres (each) | 4 to 11m | 61 to 85 MiB | 50m / 128Mi | 512Mi |

How the API values were chosen: memory request is about 1.6x the measured working set (room for the connection pool), the
limit is 3.3x so a leak shows up as an OOMKill instead of starving the node. The CPU request was kept at 100m, well above
the measured 22m: the HPA computes CPU utilisation against the request, so the 70% CPU target sits at 70m and the
requests-per-second metric triggers scaling first (see the autoscaling run below).

## Autoscaling (`make hpa-test`)

200 req/s for 150 s against 3 replicas, HPA targets: 70% CPU, 40 requests per second per pod.

| t | ready replicas | requests per second per pod |
|---|---|---|
| 0 s | 3 | 19.7 |
| 30 s | 3 | 32.6 |
| 45 s | 4 | 48.1 |
| 60 s | 5 | 62.4 |
| 150 s | 5 | 40.0 |

3 to 5 replicas, then it settles at the 40 req/s target (200 / 5). 0 failed requests out of 30,021. The HPA reacted to the
custom metric: CPU never passed 64% of its request.

## Failure drills (`make drills`)

The table is from the final clean-room run (`make down`, `make up`, `make drills`). All drills run 40 req/s of k6 traffic through `localhost:28443` (Gateway -> Service -> pods) while the failure happens.

| Drill | What happens | Failed requests |
|---|---|---|
| rollout | every API pod replaced | 0 of 2,421 |
| readiness | a release with a broken readiness probe is shipped | 0 of 2,820; the new pod stays 0/1 and the 3 old pods keep serving |
| oom | a release with a 24Mi memory limit | 0 of 2,821; the new pod is OOMKilled and crash-loops, 3 old pods keep serving, `helm rollback` restores it |
| dns | CoreDNS scaled to 0 for 35 s, one API pod killed | 0 of 2,820; the replacement pod cannot start (stays NotReady), 2 of 3 pods ready until DNS returns |
| drain | a worker without the Postgres primary is drained | 0 of 3,021; at least 2 API pods ready the whole time (PDB) |
| drain-primary | the worker with the Postgres primary is drained | 4 of 2,970 (0.13%): 3 redirects and 1 create (an earlier run lost 4 creates); p99 2 s during the failover |

The failures happen while CloudNativePG promotes the replica. The likely reason redirects are affected too is that
Redis is also moved by the drain, so codes not yet cached again must hit the database; this was not isolated.

A control run with `preStop` set to 0 also had 0 failures during a rollout at this request rate, so the zero-error rollout is
not evidence for the `preStop` delay; it comes from `maxUnavailable: 0`, readiness gating and Envoy's retries.

## What was found by running it (and fixed)

- The Postgres bootstrap hung because default-deny blocked its access to the Kubernetes API, and a plain `ipBlock` cannot
  allow it under Cilium. Fixed with a `CiliumNetworkPolicy` using the `kube-apiserver` entity (ADR 0002).
- An API pod that started before its database was ready never recovered: psycopg's `open(wait=True)` closes the pool when
  the wait times out. The pool now opens without waiting and the schema is created when the database first answers
  (covered by a unit test).
- Draining a node that published the Gateway port cut all traffic (ADR 0001): Envoy is now a DaemonSet with
  `externalTrafficPolicy: Local`.
- The helm test pod could not reach the API because it was also covered by default-deny; it now has its own narrow rule.
- `--set image.tag=<all digits>` was parsed as a number and rejected by `values.schema.json` (the schema did its job);
  the deploy script uses `--set-string`.
- The scheduler does not rebalance running pods. After a drain and uncordon everything stayed on one node, so each drain
  drill begins with a rollout to spread the pods out again.
- CloudNativePG warns that the cluster has no synchronous replication, so a primary failure can lose the most recent
  transactions. That is the default and was left as is; production would set `spec.postgresql.synchronous`.
