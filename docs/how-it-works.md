# How it works

## Two kernel timers

When a client vanishes, no FIN or RST arrives. Only the server's kernel can
notice, and it has two ways:

| Timer | Runs when | Set by |
|---|---|---|
| keepalive | the connection is idle, nothing is waiting for an ACK | Go, per socket: 15 s idle, 15 s interval, 9 probes |
| retransmission | data was sent and not acknowledged | `net.ipv4.tcp_retries2` |

headscale v0.27.1 writes a small keepalive message to every client
[every 50 to 59 seconds](https://github.com/juanfont/headscale/blob/v0.27.1/hscontrol/poll.go).
Go's keepalive needs about 150 seconds to give up (15 + 9 × 15), so the write
always comes first. From then on the retransmission timer decides.

You can see the switch in the logs in `results/`: the timer changes from
`timer:(keepalive,...)` to `timer:(on,...)`, and the retry count goes up.

## Why the keepalive sysctls do nothing here

`net.ipv4.tcp_keepalive_*` are only defaults for sockets that do not set their
own values. Go [sets its own](https://pkg.go.dev/net#KeepAliveConfig) on each
accepted connection. `scripts/measure.sh --quick` sets
`tcp_keepalive_time=60` and reads the timer of one connection once a second. If the
sysctl were used, the timer would start at 60 seconds. It never goes above 15.

The full runs show the same: 952-1009 s with the sysctls, 952-1009 s without.

## What `tcp_retries2` really means

It is not a plain count. The kernel turns it into a time budget and closes the
connection at the first retransmission after that budget
([kernel docs](https://docs.kernel.org/networking/ip-sysctl.html)):

- 15, the default: at least 924.6 seconds
- 8: about 100 seconds. RFC 1122 asks for at least 100 seconds, so do not go lower.

Add up to 59 seconds for headscale's next write, and the wait for the last
retransmission. On our local network, 8 gave 161-165 s.

The retransmission interval grows with the round trip time (RTT). On a slow path
the last retransmission can come just before the budget ends. The kernel then waits
for one more, about twice as long. By calculation, not by measurement here, this
can bring the total above 4 minutes.

## The two methods

- `podSysctl` puts the value in the pod spec. Kubernetes lists
  [`tcp_keepalive_*` as safe since 1.29, but not `tcp_retries2`](https://kubernetes.io/docs/tasks/administer-cluster/sysctl-cluster/),
  so the kubelet must allow it.
- `initContainer` writes the value to `/proc/sys` once, before headscale starts.
  All containers of a pod share one network namespace, so headscale gets the value.
  The node keeps its own.

`scripts/e2e-kind.sh` tests both. It checks the value in the pod and on the node.

## Alerts

`HeadscaleSessionChurn` uses `headscale_mapresponse_ended_total`. In v0.27.1:

- A client that disconnects is counted with `reason="done"`. The code also has
  `reason="cancelled"`, but that channel is closed only when the session is already
  over, so do not build an alert on it. A session that ends on a write error is not
  counted at all.
- The metric does not exist until the first session ends. `absent()` on it would
  fire on every fresh server.
- A dead client adds one, when its socket times out. In the
  [e2e log](../results/e2e-kind.log) three restarts of the client take the counter
  from 0 to 3, and the dead session takes it to 4.

`HeadscaleDown` uses `up == 0` and `absent(up)`. Set `alerts.job` if your scrape
job is not named after the Service. With a wrong name `absent(up)` always fires.

The default threshold (20 sessions in 15 minutes) is a starting point, not a
measured value.

## How the measurement works

`scripts/measure.sh` starts headscale and one client in their own Docker network,
and notes the client's address and port. It then drops all packets in
the client's network namespace, in both directions, so nothing tells the server.
It checks once a second whether that socket still exists. A run that hits the
time limit is reported as a timeout, never as a result. A run with a gap of more
than 10 seconds between two checks is an error: the computer probably slept.
