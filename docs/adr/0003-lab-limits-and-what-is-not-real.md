# ADR 0003: What this lab does not prove

## Status
Accepted

## Decisions and limits
- **NodePort forwarding.** External NodePort traffic that had to be forwarded to a pod on another node was dropped in this
  kind + Cilium setup (ADR 0001). The cause was not found. The design avoids it instead of fixing it, so do not read the
  DaemonSet choice as proof of a general rule.
- **Certificates.** cert-manager runs a private CA (`selfSigned` -> CA -> `linkflare-tls`). The certificate chain, renewal and
  rotation (`rotationPolicy: Always`) are real, but nothing here talks to a public ACME server because the lab has no public DNS.
  The prod overlay therefore changes durations only. A real production overlay would use an ACME `ClusterIssuer` with a DNS-01 solver.
- **Zones.** Two worker nodes carry fake `topology.kubernetes.io/zone` labels. Spread and the PDB behave as in a real
  multi-zone cluster, but there is no real failure-domain independence: it is one machine.
- **Storage.** kind's `local-path` provisioner pins a volume to its node. Postgres failover works (replica on another node is
  promoted), but a node that is lost for good takes its volume with it. A real cluster would use zonal network storage.
- **Autoscaling.** The HPA uses CPU and the custom metric `linkflare_requests_per_second` from a minimal Prometheus plus
  prometheus-adapter. The full monitoring stack with SLOs is project P7.
- **Load numbers** come from k6 running on the same host as the cluster. They show relative behaviour (zero errors while pods
  are replaced), not capacity.
- **TLS in k6** skips verification because the CA is private; `make smoke` verifies the chain with `curl --cacert`.
