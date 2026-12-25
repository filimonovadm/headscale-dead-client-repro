# headscale-ghost-node-workaround

A small Helm chart for [headscale](https://github.com/juanfont/headscale) v0.27.1.
It makes the server drop dead client connections in under 3 minutes instead of
about 16, and it alerts when clients keep reconnecting. The scripts here measure this.

## Where this comes from

- In May 2026 I worked on an incident with this problem. The fix then was
  TCP keepalive sysctls, alerts, and moving the subnet router off spot nodes.
- This repository is a later, clean reimplementation and reproduction, written
  in December 2026.
- I found `tcp_retries2` during that reproduction. It was **not** what ran in
  production.

## What breaks

A Tailscale client holds one long connection to headscale. If the client
disappears without closing it (a killed node, a dropped network path), headscale
does not know. It keeps treating the client as connected until the kernel gives
up on the socket.

If that client is a subnet router, new peers cannot use it. This is
[juanfont/headscale#3129](https://github.com/juanfont/headscale/issues/3129).

**The chart does not fix that bug.** It only makes the server notice the dead
connection sooner. The permanent fix is to upgrade headscale to v0.29 or later,
[one minor version at a time](https://headscale.net/stable/setup/upgrade/).

## Install

Read this first. `net.ipv4.tcp_retries2` is an "unsafe" sysctl in Kubernetes.

- **`initContainer`** (default): needs no kubelet change, but the cluster must
  admit a privileged init container.
- **`podSysctl`**: nothing privileged, but the kubelet must allow it with
  `--allowed-unsafe-sysctls=net.ipv4.tcp_retries2`. If it does not, every pod is
  rejected and Kubernetes keeps creating new ones. Check the kubelet first.

```sh
helm install headscale charts/headscale \
  --set serverUrl=https://headscale.example.com \
  --set persistence.enabled=true
```

The chart creates no Ingress. For alerts, add `--set serviceMonitor.enabled=true`
and `--set alerts.kind=PrometheusRule` (or `VMRule`). All options are in
[values.yaml](charts/headscale/values.yaml).

## Result

Time from a silent cut until the server's socket is gone, in seconds:

| Setting | Run 1 | Run 2 | Run 3 |
|---|---|---|---|
| kernel defaults | [952](results/defaults-1.log) | [1009](results/defaults-2.log) | [1009](results/defaults-3.log) |
| `tcp_keepalive_time/intvl/probes` = 60/10/6 | [1005](results/keepalive-1.log) | [1009](results/keepalive-2.log) | [952](results/keepalive-3.log) |
| **`tcp_retries2` = 8** (this chart) | [161](results/retries2-1.log) | [161](results/retries2-2.log) | [165](results/retries2-3.log) |

headscale v0.27.1, tailscale v1.86.5, Docker. All nine runs were done in one batch.

In a kind cluster, the chart gave 112 s with both `podSysctl` and `initContainer`
([log](results/e2e-kind.log)). The time depends on how soon after the cut headscale
writes to the client.

Run it yourself:

```sh
scripts/measure.sh --quick    # about a minute, only Docker needed
scripts/measure.sh --runs 3   # about 17 minutes, only Docker needed
scripts/e2e-kind.sh           # a few minutes, needs kind, helm, kubectl
scripts/check-chart.sh        # lint, render checks, alert unit tests
```

Keep the computer awake during a full run (on macOS: `caffeinate -s -i`).

## What did not work, and why

The `tcp_keepalive_*` sysctls change nothing for headscale:

1. headscale is written in Go. Go sets its own keepalive timers on every
   connection it accepts, so the sysctls are not used. With
   `tcp_keepalive_time=60`, the timer still never goes above 15 seconds
   ([log](results/quick.log)).
2. headscale writes to each client about once a minute. After that write there
   is unacknowledged data, and the kernel counts retransmissions instead of
   keepalive probes. `tcp_retries2` sets that limit.

The chart can still set them (`tcpKeepalives.enabled`), but they are off by default.

More detail: [docs/how-it-works.md](docs/how-it-works.md).

## Limits

- The times were measured on a local bridge network. They depend on the round
  trip time. By calculation, a slower path can take more than 4 minutes.
- A closed socket does not prove that peers can use the subnet router again.
- `tcp_retries2` applies to every TCP connection of the headscale pod. A live
  client that is cut off for a few minutes is dropped too, and must reconnect.
- Envoy or any other proxy in front of headscale is **untested**. With a proxy,
  headscale's socket ends at the proxy, not at the client.
- The churn alert is for clients that reconnect again and again. One dead client
  adds only one to the counter, late, so it does not fire the alert.
- This is not a complete production chart: no OIDC, no DERP server, no HA.
- The optional subnet router keeps no state. When its pod is replaced, it joins as a
  new node, and its routes do not work until they are approved again. Use
  `autoApprovers` in the headscale policy, or approve them by hand.
- Only headscale v0.27.1 was tested.

## License

[MIT](LICENSE)
