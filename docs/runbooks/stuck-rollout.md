# Runbook: a rollout is stuck

## Symptom
`kubectl rollout status deploy/linkflare` hangs or reports `ProgressDeadlineExceeded`. The service is still answering.

## Why traffic is unaffected
`maxUnavailable: 0` means the old ReplicaSet is not scaled down until a new pod is Ready. A pod that crash-loops (OOM) or never
passes readiness therefore never replaces a working one.

## Steps
1. See which pods are new and why they are not Ready:
   `kubectl -n linkflare get pods -l app.kubernetes.io/component=api` and `kubectl -n linkflare describe pod <new-pod>`.
2. Reason `OOMKilled` under *Last State*: the memory limit is too low. `Readiness probe failed`: the probe path/port is wrong or
   the database is unreachable (`kubectl -n linkflare logs <pod>`; the app logs `database not ready at startup`).
3. Roll back: `helm rollback linkflare -n linkflare` (or `kubectl rollout undo deploy/linkflare`).
4. Fix the values, run `helm lint` and `make lint`, redeploy.

Reproduce both cases on purpose with `make drill-oom` and `make drill-readiness`.
