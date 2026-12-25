#!/usr/bin/env bash
# Three headscale servers, one client each. All clients lose the network silently.
# Watch which servers still say that the dead client is online. Needs only Docker.
#   ./repro.sh            about 4 minutes
#   ./repro.sh 0.29.9     another headscale version
set -euo pipefail

version=${1:-0.27.1}
limit=${LIMIT:-240} # seconds to watch after the cut
root=$(cd "$(dirname "$0")" && pwd)
id=dead-client-repro-$$
servers="default keepalive retries2"
tools=nicolaka/netshoot:v0.15

# shellcheck disable=SC2317,SC2329 # called by the trap
cleanup() {
  for s in $servers; do
    docker rm -fv "$id-$s-server" "$id-$s-client" >/dev/null 2>&1 || true
    docker network rm "$id-$s" >/dev/null 2>&1 || true
  done
}
trap cleanup EXIT
trap 'exit 130' INT TERM

start() { # NAME [docker options for the server]
  local n=$id-$1 key
  shift
  docker network create "$n" >/dev/null
  docker run -d --name "$n-server" --network "$n" --network-alias hs "$@" \
    -v "$root/config:/etc/headscale:ro" --tmpfs /var/lib/headscale \
    --tmpfs /var/run/headscale "headscale/headscale:$version" serve >/dev/null
  for _ in $(seq 30); do
    docker exec "$n-server" headscale users create test >/dev/null 2>&1 && break
    sleep 1
  done
  key=$(docker exec "$n-server" headscale preauthkeys create -u 1 2>/dev/null | tail -1)
  docker run -d --name "$n-client" --network "$n" -e TS_AUTHKEY="$key" -e TS_USERSPACE=true \
    -e TS_EXTRA_ARGS=--login-server=http://hs:8080 tailscale/tailscale:v1.86.5 >/dev/null
}

online() { # NAME: what headscale says about its only client
  docker exec "$id-$1-server" headscale nodes list -o json 2>/dev/null |
    grep -Eq '"online": *true' && echo online || echo offline
}

echo "headscale $version: starting three servers"
start default
start keepalive --sysctl net.ipv4.tcp_keepalive_time=60 \
  --sysctl net.ipv4.tcp_keepalive_intvl=10 --sysctl net.ipv4.tcp_keepalive_probes=6
start retries2 --sysctl net.ipv4.tcp_retries2=8
for s in $servers; do
  for _ in $(seq 60); do [ "$(online "$s")" = online ] && break; sleep 1; done
  [ "$(online "$s")" = online ] || { echo "client of $s did not connect"; exit 1; }
done
sleep 5

for s in $servers; do # drop every packet, so no FIN or RST reaches the server
  docker run --rm --cap-add NET_ADMIN --network "container:$id-$s-client" $tools \
    sh -c 'iptables -I INPUT -j DROP; iptables -I OUTPUT -j DROP'
done
cut=$(date +%s)
echo "all clients are cut off now. What does headscale say?"
printf '%-8s %-10s %-15s %s\n' time default tcp_keepalive_* tcp_retries2=8
while :; do
  t=$(($(date +%s) - cut)) a=$(online default) b=$(online keepalive) c=$(online retries2)
  printf '%-8s %-10s %-15s %s\n' "${t}s" "$a" "$b" "$c"
  [ "$t" -lt "$limit" ] && [ "$a$b$c" != offlineofflineoffline ] || break
  sleep 15
done
