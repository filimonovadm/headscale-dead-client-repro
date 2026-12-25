# headscale-dead-client-repro

TCP keepalive settings do **not** help [headscale](https://github.com/juanfont/headscale)
find a dead client. `tcp_retries2` does.

A client loses its network. Headscale still shows it as online for **17 minutes**, with
or without keepalive settings. With `tcp_retries2=8`, it takes **3 minutes**.

![Default headscale, tcp_keepalive_* and tcp_retries2=8](demo.gif)

## Why

Headscale sends data to each client every minute. A dead client does not answer.

- **Keepalive does not help.** Headscale is written in Go, and Go sets its own keepalive
  values for each connection. The Linux settings `tcp_keepalive_*` are not used. Also,
  Linux does not use keepalive while it waits for an answer to sent data.
- **`tcp_retries2` helps.** Linux sends the data again and again: 15 times by default,
  about 16 minutes. With 8 retries, it is about 2 minutes. Then Linux closes the
  connection, and headscale sees that the client is offline.

## Try it

You need only Docker. It takes 4 minutes.

```sh
./repro.sh          # headscale 0.27.1
./repro.sh 0.29.9   # another version
```

The script starts three headscale servers with one client each: default, with
`tcp_keepalive_*` (60/10/6), and with `tcp_retries2=8`. Then it drops all network packets
of all clients. To see the default server change too, run `LIMIT=1200 ./repro.sh`
(about 18 minutes).

## The setting

Set this for the headscale container or pod:

```
net.ipv4.tcp_retries2=8
```

- **Docker:** `docker run --sysctl net.ipv4.tcp_retries2=8 ...`
- **Kubernetes:** `securityContext.sysctls` in the pod. The kubelet must allow it:
  `--allowed-unsafe-sysctls=net.ipv4.tcp_retries2`.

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
