#!/usr/bin/env bash
# Lint the chart, check what each option renders, unit-test the alerts.
# Needs helm and Docker (for promtool).
set -euo pipefail
export LC_ALL=C

PROMETHEUS_IMAGE=prom/prometheus:v3.5.0

root=$(cd "$(dirname "$0")/.." && pwd)
chart=$root/charts/headscale
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
render() { helm template t "$chart" "$@" >"$tmp/out"; }
has() { grep -qF -- "$1" "$tmp/out" || fail "$name: missing: $1"; }
hasnt() { ! grep -qF -- "$1" "$tmp/out" || fail "$name: unexpected: $1"; }
kinds() { # the exact list of rendered kinds, sorted
  local got
  got=$(sed -n 's/^kind: //p' "$tmp/out" | sort | tr '\n' ' ')
  [ "$got" = "$1 " ] || fail "$name: expected kinds [$1], got [$got]"
}
# check NAME [helm args...]: render, then the caller asserts on the output
check() { name=$1; shift; render "$@" || fail "$name: does not render"; echo "ok: $name renders"; }
rejects() {
  if render "$@" 2>"$tmp/err"; then fail "should not render: $*"; fi
  grep -q 'must be' "$tmp/err" || fail "wrong error for $*: $(cat "$tmp/err")"
  echo "ok: rejects $2"
}

helm lint "$chart"

check defaults
kinds "ConfigMap Deployment Service"
has 'replicas: 1'
has 'type: Recreate'
has 'image: "headscale/headscale:0.27.1"'
has 'echo 8 > /proc/sys/net/ipv4/tcp_retries2'
hasnt 'sysctls:'
hasnt tcp_keepalive

check podSysctl --set deadPeer.method=podSysctl
grep -A1 'name: net.ipv4.tcp_retries2' "$tmp/out" | grep -q 'value: "8"' || fail "retries2 is not 8"
hasnt 'privileged: true'

check "podSysctl with another value" --set deadPeer.method=podSysctl --set deadPeer.retries2=9
grep -A1 'name: net.ipv4.tcp_retries2' "$tmp/out" | grep -q 'value: "9"' || fail "retries2 is not 9"

check initContainer --set deadPeer.method=initContainer --set deadPeer.retries2=9
has 'echo 9 > /proc/sys/net/ipv4/tcp_retries2'
[ "$(grep -c 'privileged: true' "$tmp/out")" = 1 ] || fail "expected one privileged container"
hasnt 'sysctls:'
hasnt hostNetwork

check "method none" --set deadPeer.method=none
hasnt tcp_retries2
hasnt 'sysctls:'
hasnt 'privileged: true'

check "empty extraConfig" --set extraConfig=null

rejects --set deadPeer.method=other
rejects --set deadPeer.retries2=0

check keepalives --set tcpKeepalives.enabled=true
has 'name: net.ipv4.tcp_keepalive_time'
has 'name: net.ipv4.tcp_keepalive_intvl'
has 'name: net.ipv4.tcp_keepalive_probes'

check persistence --set persistence.enabled=true
kinds "ConfigMap Deployment PersistentVolumeClaim Service"
has 'claimName: t-headscale'

check ServiceMonitor --set serviceMonitor.enabled=true
kinds "ConfigMap Deployment Service ServiceMonitor"

cat >"$tmp/router.yaml" <<'EOF'
subnetRouter:
  enabled: true
  nodeAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      nodeSelectorTerms:
        - matchExpressions:
            - {key: example.com/capacity-type, operator: In, values: [on-demand]}
  tolerations:
    - {key: example.com/dedicated, operator: Exists}
EOF
check "subnet router" -f "$tmp/router.yaml"
kinds "ConfigMap Deployment Deployment Service"
has 'example.com/capacity-type'
has 'example.com/dedicated'

rejects --set alerts.kind=Other
for kind in VMRule PrometheusRule; do
  check "$kind" --set "alerts.kind=$kind"
  kinds "$(printf '%s\n' ConfigMap Deployment Service "$kind" | sort | xargs)"
  helm template t "$chart" --set "alerts.kind=$kind" -s templates/alerts.yaml |
    sed '1,/^spec:/d; s/^  //' >"$tmp/$kind"
done
cmp "$tmp/VMRule" "$tmp/PrometheusRule" || fail "the two kinds have different rules"
echo "ok: both kinds have the same rules"

mkdir "$tmp/prom"
cp "$tmp/PrometheusRule" "$tmp/prom/rules.yaml"
cp "$root/tests/alerts_test.yaml" "$tmp/prom/"
for cmd in "check rules rules.yaml" "test rules alerts_test.yaml"; do
  # shellcheck disable=SC2086 # $cmd is a list of words
  docker run --rm --user "$(id -u)" -v "$tmp/prom:/w:ro" -w /w \
    --entrypoint promtool "$PROMETHEUS_IMAGE" $cmd
done
echo "all chart checks passed"
