#!/usr/bin/env bash
# Measure how long headscale keeps the TCP socket of a client that vanished.
# Needs only Docker. See usage() below.
# shellcheck disable=SC2016 # the quoted scripts expand inside the tools container
set -euo pipefail

HEADSCALE_IMAGE=headscale/headscale:0.27.1
TAILSCALE_IMAGE=tailscale/tailscale:v1.86.5
TOOLS_IMAGE=nicolaka/netshoot:v0.15
SLOW_AFTER=240 # a retries2 run slower than this makes the script fail
MAX_GAP=10     # seconds between two looks at the socket; more means the computer slept

usage() {
  cat <<'EOF'
Usage: scripts/measure.sh [options] [variant...]

Variants (default: all three, in parallel):
  defaults    kernel defaults
  keepalive   net.ipv4.tcp_keepalive_time/intvl/probes = 60/10/6
  retries2    net.ipv4.tcp_retries2 = 8

Options:
  --runs N       runs per variant, all in parallel (default 1)
  --out DIR      where to store the logs (default .tmp/measure/<UTC time>)
  --timeout SEC  give up after SEC seconds (default 1500)
  --quick        about a minute: show that headscale ignores tcp_keepalive_time
  -h, --help     this text

A full run of defaults or keepalive takes about 17 minutes. Keep the computer
awake (macOS: caffeinate -s -i scripts/measure.sh). A run that was put to sleep is
reported as an error, not as a result.
EOF
}

die() { echo "error: $*" >&2; exit 2; }
is_number() { case $1 in '' | *[!0-9]* | 0*) return 1 ;; esac; }

runs=1 out='' timeout=1500 quick=no variants=()
while [ $# -gt 0 ]; do
  case $1 in
    --runs | --out | --timeout)
      [ $# -ge 2 ] || die "$1 needs a value"
      case $1 in --runs) runs=$2 ;; --out) out=$2 ;; --timeout) timeout=$2 ;; esac
      shift 2 ;;
    --quick) quick=yes; shift ;;
    -h | --help) usage; exit 0 ;;
    defaults | keepalive | retries2) variants+=("$1"); shift ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done
is_number "$runs" || die "--runs must be a positive number"
is_number "$timeout" || die "--timeout must be a positive number"
if [ ${#variants[@]} -eq 0 ]; then variants=(defaults keepalive retries2); fi

root=$(cd "$(dirname "$0")/.." && pwd)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
run_id=ghost-$stamp-$$
label=headscale-ghost-node-workaround.run=$run_id
out=${out:-$root/.tmp/measure/$stamp}
mkdir -p "$out"

# Remove only what carries this run's label. A `docker run` that was in flight
# when we were interrupted can still create a container, so look several times.
# shellcheck disable=SC2317,SC2329 # called by the trap
cleanup() {
  status=$?
  trap - EXIT
  trap '' INT TERM HUP
  for pid in $(jobs -p); do kill "$pid" 2>/dev/null || true; done
  clean=0
  while [ "$clean" -lt 3 ]; do
    left="$(docker ps -aq --filter "label=$label") $(docker network ls -q --filter "label=$label")"
    if [ "$left" = " " ]; then
      clean=$((clean + 1))
    else
      clean=0
      docker ps -aq --filter "label=$label" | xargs docker rm -fv >/dev/null 2>&1 || true
      docker network ls -q --filter "label=$label" | xargs docker network rm >/dev/null 2>&1 || true
    fi
    sleep 1
  done
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# tools CONTAINER COMMAND...: run a command in the network namespace of CONTAINER.
# The headscale image has no shell and no ss.
tools() {
  local target=$1
  shift
  docker run --rm --label "$label" --cap-add NET_ADMIN --network "container:$target" "$TOOLS_IMAGE" "$@"
}

# start NAME VARIANT: headscale and one client in their own network.
start() {
  local name=$1 key='' i sysctls=()
  case $2 in
    keepalive) sysctls=(--sysctl net.ipv4.tcp_keepalive_time=60
      --sysctl net.ipv4.tcp_keepalive_intvl=10 --sysctl net.ipv4.tcp_keepalive_probes=6) ;;
    retries2) sysctls=(--sysctl net.ipv4.tcp_retries2=8) ;;
  esac
  docker network create --label "$label" "$name" >/dev/null
  docker run -d --name "$name-hs" --label "$label" --network "$name" --network-alias hs \
    ${sysctls[@]+"${sysctls[@]}"} -v "$root/scripts/measure:/etc/headscale:ro" \
    --tmpfs /var/lib/headscale --tmpfs /var/run/headscale "$HEADSCALE_IMAGE" serve >/dev/null
  for i in $(seq 30); do
    docker exec "$name-hs" headscale users create test >/dev/null 2>&1 && break
    [ "$i" -lt 30 ] || { echo "headscale did not start"; docker logs "$name-hs" 2>&1 | tail -5; return 1; }
    sleep 1
  done
  key=$(docker exec "$name-hs" headscale preauthkeys create -u 1 2>/dev/null | tail -1)
  docker run -d --name "$name-ts" --label "$label" --network "$name" \
    -e TS_AUTHKEY="$key" -e TS_USERSPACE=true -e TS_EXTRA_ARGS=--login-server=http://hs:8080 \
    "$TAILSCALE_IMAGE" >/dev/null
  client_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$name-ts")

  # Wait until the client has had exactly one unchanged connection for 5 s.
  client_port=$(tools "$name-hs" sh -c '
    last= same=0
    for i in $(seq 90); do
      ports=$(ss -Htn state established "sport = :8080 and dst = $1" | sed "s/.*://;s/ *$//")
      if [ -n "$ports" ] && [ "$ports" = "$last" ] && [ "$(echo "$ports" | wc -l)" -eq 1 ]; then
        same=$((same + 1))
      else
        same=0
      fi
      [ "$same" -lt 5 ] || { echo "$ports"; exit 0; }
      last=$ports
      sleep 1
    done
    exit 1' sh "$client_ip") || { echo "client did not settle on one connection"; return 1; }
}

describe() {
  local name=$1
  echo "headscale: $(docker exec "$name-hs" headscale version | head -1) ($HEADSCALE_IMAGE)"
  echo "tailscale: $(docker exec "$name-ts" tailscale version | head -1) ($TAILSCALE_IMAGE)"
  echo "kernel:    $(docker exec "$name-ts" uname -r)"
  echo "sysctls in the server's network namespace:"
  tools "$name-hs" sysctl net.ipv4.tcp_retries2 net.ipv4.tcp_keepalive_time \
    net.ipv4.tcp_keepalive_intvl net.ipv4.tcp_keepalive_probes | sed 's/^/  /'
  echo "client connection: $client_ip:$client_port"
}

# measure VARIANT NUMBER: one full run. Prints the log, ends with a "result:" line.
measure() {
  local variant=$1 name=$run_id-$1-$2 cut_at rc=0
  echo "variant:   $variant"
  echo "run:       $2"
  start "$name" "$variant" || { echo "result: error"; return 1; }
  describe "$name"

  # The silent cut: drop every packet in both directions. No FIN, no RST.
  cut_at=$(tools "$name-ts" sh -c 'iptables -I INPUT -j DROP && iptables -I OUTPUT -j DROP && date +%s') ||
    { echo "result: error (cut failed)"; return 1; }
  echo "client cut at $(now), waiting for the server socket to disappear"

  # The timer runs in one container, so Docker start-up time does not add to it.
  tools "$name-hs" sh -c '
    last=-20 prev=0
    while :; do
      line=$(ss -Htnao "sport = :8080 and dst = $1 and dport = :$2") ||
        { echo "result: error (ss failed)"; exit 1; }
      t=$(($(date +%s) - $3))
      [ $((t - prev)) -le $5 ] ||
        { echo "result: error (no look at the socket from ${prev}s to ${t}s, did the computer sleep?)"; exit 1; }
      prev=$t
      if [ -z "$line" ]; then
        [ "$last" -ge 0 ] || { echo "result: error (no socket at the first look)"; exit 1; }
        echo "${t}s socket gone"; exit 0
      fi
      if [ "$t" -ge $4 ]; then echo "${t}s $line"; exit 3; fi
      if [ $((t - last)) -ge 20 ]; then echo "${t}s $line"; last=$t; fi
      sleep 1
    done' sh "$client_ip" "$client_port" "$cut_at" "$timeout" "$MAX_GAP" | tee "$out/.$name" || rc=$?

  if [ "$rc" -eq 3 ]; then
    echo "finished at $(now)"
    echo "result: timeout (socket still open, limit ${timeout}s)"
    return 1
  fi
  [ "$rc" -eq 0 ] || { echo "result: error"; return 1; }
  echo "finished at $(now)"
  # The result only counts if both ends were alive the whole time.
  [ "$(docker inspect -f '{{.State.Running}}' "$name-hs" "$name-ts" | sort -u)" = true ] ||
    { echo "result: error (a container stopped during the run)"; return 1; }
  seconds=$(sed -n 's/^\([0-9]*\)s socket gone$/\1/p' "$out/.$name")
  echo "result: $seconds seconds"
  if [ "$variant" = retries2 ] && [ "$seconds" -gt "$SLOW_AFTER" ]; then
    echo "note: slower than $SLOW_AFTER s"
    return 1
  fi
}

quick() {
  local name=$run_id-quick rc=0
  start "$name" keepalive || return 1
  describe "$name"
  echo "keepalive timer of this connection, once a second for 30 s:"
  tools "$name-hs" sh -c '
    for i in $(seq 30); do
      line=$(ss -Htno state established "sport = :8080 and dst = $1 and dport = :$2")
      echo "  $i ${line:-no socket}"
      sleep 1
    done' sh "$client_ip" "$client_port" | tee "$out/quick.samples" || return 1
  # ss prints the time left, for example 14sec, 9.231sec, 062ms or 1min4sec.
  awk '
    /timer:\(keepalive,/ {
      t = $0; sub(/.*timer:\(keepalive,/, "", t); sub(/,.*/, "", t)
      if (t ~ /min/) s = 60; else if (t ~ /ms$/) s = t / 1000; else s = t + 0
      n++; if (s > max) max = s; if (s > 15) bad++
    }
    /no socket/ { lost++ }
    END {
      printf "%d keepalive samples, longest time left %.3f s\n", n, max
      if (n >= 10 && !bad && !lost) {
        print "PASS: tcp_keepalive_time is 60, but the timer never exceeds 15 s. headscale ignores the sysctl."
        exit 0
      }
      print "FAIL: need at least 10 samples of one connection, all 15 s or less"
      exit 1
    }' "$out/quick.samples" || rc=$?
  rm -f "$out/quick.samples"
  return "$rc"
}

for image in "$HEADSCALE_IMAGE" "$TAILSCALE_IMAGE" "$TOOLS_IMAGE"; do
  docker image inspect "$image" >/dev/null 2>&1 || docker pull -q "$image"
done

# Work runs in the background and we wait: an interrupt is then handled at once.
if [ "$quick" = yes ]; then
  { quick 2>&1 | tee "$out/quick.log"; } &
  wait $!
  exit
fi

logs=() pids=() failed=0
for variant in "${variants[@]}"; do
  for n in $(seq "$runs"); do
    [ ! -e "$out/$variant-$n.log" ] || die "$out/$variant-$n.log exists, not overwriting it"
  done
done
for variant in "${variants[@]}"; do
  for n in $(seq "$runs"); do
    measure "$variant" "$n" >"$out/$variant-$n.log" 2>&1 &
    pids+=($!) logs+=("$variant-$n")
  done
done
echo "started ${#pids[@]} runs in parallel, logs in $out"
for i in "${!pids[@]}"; do
  wait "${pids[$i]}" || failed=1
  rm -f "$out/.$run_id-${logs[$i]}"
  printf '%-14s %s\n' "${logs[$i]}" "$(grep '^result:' "$out/${logs[$i]}.log" | tail -1 || true)"
done
exit "$failed"
