#!/usr/bin/env bash
# Install the chart in a throwaway kind cluster, silently cut a client and check
# that headscale's socket goes away. Both dead-peer methods run in parallel.
# Needs Docker, kind, helm and kubectl. Takes a few minutes.
# shellcheck disable=SC2016 # the quoted scripts expand on the kind node
set -euo pipefail

NODE_IMAGE=kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5
LIMIT=240    # seconds after the cut
MAX_GAP=10   # seconds between two looks at the socket; more means the computer slept
RECONNECTS=3 # client restarts for the churn metric

root=$(cd "$(dirname "$0")/.." && pwd)
cluster=ghost-e2e-$(date -u +%H%M%S)-$$
node=$cluster-control-plane
tmp=$(mktemp -d)
export KUBECONFIG=$tmp/kubeconfig # never the user's own

# shellcheck disable=SC2317,SC2329 # called by the trap
cleanup() {
  status=$?
  trap - EXIT
  trap '' INT TERM HUP
  for pid in $(jobs -p); do kill "$pid" 2>/dev/null || true; done
  kind delete cluster --name "$cluster" --kubeconfig "$KUBECONFIG" || status=1
  rm -rf "$tmp"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# on_node SCRIPT ARGS...: run a script on the kind node, which has nsenter and ss.
on_node() { docker exec "$node" bash -euc "$1" bash "${@:2}"; }

# pid_of NAMESPACE CONTAINER: host pid of the running container
pid_of() {
  on_node 'crictl inspect -o go-template --template "{{.info.pid}}" "$(
    crictl ps -q --state Running --name "^$2\$" --label "io.kubernetes.pod.namespace=$1")"' "$1" "$2"
}

# The series that the churn alert uses, summed. It is 0 before any session ended.
ended() {
  on_node 'nsenter -t "$1" -n curl -sf http://localhost:9090/metrics' "$server_pid" |
    awk '/^headscale_mapresponse_ended_total[{]/ { n += $2 } END { print n + 0 }'
}

# port: port of the client's only connection, once it has not changed for 5 s
port() {
  on_node '
    last= same=0
    for _ in $(seq 60); do
      ports=$(nsenter -t "$1" -n ss -Htn state established "sport = :8080 and dst = $2" | sed "s/.*://;s/ *$//")
      if [[ $ports =~ ^[0-9]+$ && $ports = "$last" ]]; then same=$((same + 1)); else same=0; fi
      if [ "$same" -ge 5 ]; then echo "$ports"; exit 0; fi
      last=$ports
      sleep 1
    done
    echo "client did not settle on one connection" >&2
    exit 1' "$server_pid" "$client_ip"
}

router_ip() {
  kubectl -n "$1" get pod -l app.kubernetes.io/component=subnet-router \
    --field-selector status.phase=Running -o jsonpath='{.items[0].status.podIP}'
}

# test_method METHOD NAMESPACE
test_method() {
  set -e
  local ns=$2 key before after retries2 client_port cut_at
  helm install headscale "$root/charts/headscale" -n "$ns" --create-namespace \
    --set "deadPeer.method=$1" --wait --timeout 5m >/dev/null
  server_pid=$(pid_of "$ns" headscale)
  retries2=$(on_node 'nsenter -t "$1" -n sysctl -n net.ipv4.tcp_retries2' "$server_pid")
  echo "tcp_retries2 in the pod: $retries2, on the node: $(on_node 'sysctl -n net.ipv4.tcp_retries2')"
  [ "$retries2" = 8 ] || { echo "FAIL: tcp_retries2 is not 8"; return 1; }

  # The client is the chart's own subnet router.
  kubectl -n "$ns" exec deploy/headscale -- /ko-app/headscale users create test >/dev/null 2>&1
  key=$(kubectl -n "$ns" exec deploy/headscale -- /ko-app/headscale preauthkeys create -u 1 --reusable 2>/dev/null | tail -1)
  kubectl -n "$ns" create secret generic subnet-router-auth --from-literal=authkey="$key" >/dev/null
  helm upgrade headscale "$root/charts/headscale" -n "$ns" --reuse-values \
    --set subnetRouter.enabled=true --wait --timeout 5m >/dev/null
  client_ip=$(router_ip "$ns")
  client_port=$(port)

  # Each restart of the router ends one session and starts another.
  before=$(ended)
  for _ in $(seq "$RECONNECTS"); do
    kubectl -n "$ns" rollout restart deploy/headscale-subnet-router >/dev/null
    kubectl -n "$ns" rollout status deploy/headscale-subnet-router --timeout 2m >/dev/null
    client_ip=$(router_ip "$ns")
    client_port=$(port)
  done
  after=$(ended)
  echo "headscale_mapresponse_ended_total: $before before, $after after $RECONNECTS reconnects"
  [ "$((after - before))" -ge "$RECONNECTS" ] || { echo "FAIL: the churn metric did not rise"; return 1; }

  # The silent cut: the node drops every packet from and to the client pod.
  on_node 'nsenter -t "$1" -n ss -Htno state established "sport = :8080 and dst = $2 and dport = :$3" | grep .' \
    "$server_pid" "$client_ip" "$client_port" || { echo "FAIL: no client socket before the cut"; return 1; }
  cut_at=$(on_node 'iptables -I FORWARD -s "$1" -j DROP; iptables -I FORWARD -d "$1" -j DROP; date +%s' "$client_ip")
  echo "client $client_ip:$client_port cut"
  on_node '
    prev=0
    while :; do
      line=$(nsenter -t "$1" -n ss -Htnao "sport = :8080 and dst = $2 and dport = :$3")
      t=$(($(date +%s) - $4))
      if [ $((t - prev)) -gt "$6" ]; then echo "FAIL: no look at the socket from ${prev}s to ${t}s, did the computer sleep?"; exit 1; fi
      prev=$t
      if [ -z "$line" ]; then break; fi
      if [ "$t" -gt "$5" ]; then echo "FAIL: socket still open after ${t}s: $line"; exit 1; fi
      sleep 1
    done
    if [ "$t" -lt 5 ] || [ "$t" -gt "$5" ]; then echo "FAIL: socket gone after ${t}s, expected 5 to $5"; exit 1; fi
    echo "server socket gone after ${t}s"' "$server_pid" "$client_ip" "$client_port" "$cut_at" "$LIMIT" "$MAX_GAP"
  # The socket must be gone because the kernel gave up, not because the pod died.
  [ "$(pid_of "$ns" headscale)" = "$server_pid" ] || { echo "FAIL: headscale restarted"; return 1; }
  sleep 2
  echo "headscale_mapresponse_ended_total: $(ended) after the dead session timed out"
  echo "PASS"
}

echo "creating kind cluster $cluster"
kind create cluster -q --name "$cluster" --image "$NODE_IMAGE" --kubeconfig "$KUBECONFIG" --wait 3m --config - <<'EOF'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    kubeadmConfigPatches:
      - |
        kind: KubeletConfiguration
        allowedUnsafeSysctls: ["net.ipv4.tcp_retries2"]
EOF

(test_method podSysctl pod-sysctl) > >(sed 's/^/[podSysctl] /') 2>&1 &
first=$!
(test_method initContainer init-container) > >(sed 's/^/[initContainer] /') 2>&1 &
second=$!
failed=0
wait "$first" || { echo "podSysctl failed"; failed=1; }
wait "$second" || { echo "initContainer failed"; failed=1; }
sleep 1 # let the last output lines through
[ "$failed" = 0 ] && echo "e2e passed"
exit "$failed"
