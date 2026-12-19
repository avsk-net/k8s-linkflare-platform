# ADR 0002: Cilium as the CNI and default-deny NetworkPolicies

## Status
Accepted

## Context
kind's default CNI (kindnet) does not enforce NetworkPolicy, so a policy written against it would be accepted and silently
ignored. A policy that is never enforced is worse than none, because it looks like a control.

## Decision
- Install Cilium as the CNI (`disableDefaultCNI: true` in the kind config). Cilium enforces the standard
  `networking.k8s.io/v1` NetworkPolicy, so the chart stays portable and does not depend on Cilium CRDs.
- The chart ships a `default-deny` policy for ingress and egress, then one policy per allowed flow:
  DNS, Envoy -> API, Prometheus -> API, API -> Redis, API -> Postgres, Postgres <-> Postgres, operator -> Postgres.
- `make smoke` proves enforcement instead of assuming it: a pod in another namespace tries to reach the API and must fail.

## Consequences
- The CloudNativePG instance manager talks to the Kubernetes API, so Postgres needs egress to it. The first attempt was a
  standard NetworkPolicy `ipBlock` for the control-plane address. That did not work: Cilium does not match cluster node
  addresses with `ipBlock`, so the Postgres bootstrap hung with the API request timing out (found on the first deploy).
  The fix is the one Cilium-specific object in the chart, a `CiliumNetworkPolicy` with `toEntities: [kube-apiserver]`
  (`networkPolicy.cilium`, default on).
- kube-proxy is left in place. Replacing it with Cilium's eBPF service load balancing is a valid next step but adds nothing
  to what this project demonstrates.
