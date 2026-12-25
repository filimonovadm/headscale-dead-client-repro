# headscale-ghost-node-workaround

A client loses its network. By default, [headscale](https://github.com/juanfont/headscale)
shows it as **online for 17 more minutes**. With one Linux setting, it takes **3 minutes**.

![Default headscale compared with tcp_retries2=8](demo.gif)

## Solution

Set this for the headscale container or pod:

```
net.ipv4.tcp_retries2=8
```

- **Docker:** `docker run --sysctl net.ipv4.tcp_retries2=8 ...`
- **Kubernetes:** `securityContext.sysctls` in the pod. The kubelet must allow it:
  `--allowed-unsafe-sysctls=net.ipv4.tcp_retries2`.

## Try it

You need only Docker. It takes 4 minutes.

```sh
./repro.sh          # headscale 0.27.1
./repro.sh 0.29.9   # another version
```

The script starts two headscale servers with one client each: one server is default, one
has the setting. Then it drops all network packets of both clients.

## Why it works

Headscale sends data to each client every minute. A dead client does not answer, and Linux
sends the data again and again. The default is 15 retries, about 16 minutes. With 8 retries,
it is about 2 minutes. Then Linux closes the connection, and headscale sees that the client
is offline.

TCP keepalive settings (`tcp_keepalive_*`) do not help. Headscale is written in Go, and Go
sets its own values.

## Is it fixed in headscale?

Partly. Since v0.29.0 (June 2026), headscale checks subnet routers itself, but only if two
or more routers have the same route. For other clients, v0.29.9 gives the same result as in
the demo. See [#2129](https://github.com/juanfont/headscale/issues/2129) and
[#3129](https://github.com/juanfont/headscale/issues/3129).

## Limits

- The setting changes all TCP connections of the container or pod.
- On a slow network, it can take longer than 3 minutes.
- Not tested with a proxy. If you use one, the proxy needs this setting too.

Full output of the demo: [demo.txt](demo.txt). [MIT License](LICENSE)
