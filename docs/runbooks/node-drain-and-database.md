# Runbook: draining a node that hosts the Postgres primary

1. Check which node hosts the primary: `kubectl -n linkflare get cluster linkflare-pg -o jsonpath='{.status.currentPrimary}'`
   then `kubectl -n linkflare get pod <primary> -o wide`.
2. CloudNativePG protects the primary with its own PodDisruptionBudget, so a plain `kubectl drain` waits on that pod.
   Switch over first so the primary moves to the replica on another node, then drain.
3. After the drain: `kubectl uncordon <node>`; the operator rebuilds the replica on that node.
4. The local-path volume is pinned to its node. If a node is gone for good, delete the PVC of the dead instance and let the
   operator clone a new replica from the primary.
