# ADR 0001: Gateway API with Envoy Gateway instead of an Ingress controller

## Status
Accepted

## Context
The app needs TLS termination, an HTTP-to-HTTPS redirect and per-route retries and timeouts. Ingress can express the host and
path only; everything else is controller-specific annotations that do not carry over to another controller.

## Decision
Use the Gateway API (`GatewayClass`, `Gateway`, `HTTPRoute`) implemented by Envoy Gateway.

- Roles are separate. The platform owns the `Gateway` and its certificate in the `gateway` namespace. The application owns its
  `HTTPRoute` in its own namespace. The Gateway's `allowedRoutes` decides who may attach.
- Redirect, timeouts and request mirroring are typed fields of the API (`RequestRedirect`, `timeouts`), not annotations.
- Retry policy is the one thing the standard API does not cover yet, so it uses Envoy Gateway's `BackendTrafficPolicy`.
  That is an extension, and it is the only controller-specific object in the chart.

## Consequences
- Moving to another Gateway API implementation means replacing the `EnvoyProxy` and `BackendTrafficPolicy` objects only.
- The data plane runs as pods that the controller creates for each Gateway. NetworkPolicies therefore have to allow the
  `envoy-gateway-system` namespace to reach the API pods.
- On kind there is no cloud load balancer, so the data-plane Service is a fixed NodePort that kind publishes on localhost.
  In a cloud cluster that would be `type: LoadBalancer`.
- **Envoy runs as a DaemonSet with `externalTrafficPolicy: Local`.** The first version was a 2-replica Deployment. Draining
  the node that published the port then made every request hang (about 60 s of failures), and the same happened for a request
  sent to the control-plane node: external NodePort traffic that had to be forwarded to an Envoy on another node was dropped
  in this kind + Cilium setup. Switching to kube-proxy replacement did not change that, and the root cause was not chased.
  With one Envoy per node and `Local` traffic policy, traffic always lands on a local Envoy, and `kubectl drain
  --ignore-daemonsets` leaves it in place. That gave 0 failed requests while a node was drained.
