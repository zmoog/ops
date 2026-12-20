#!/usr/bin/env bash
# Run on fakeclassic, where the Docker bridge is directly reachable.
set -euo pipefail

context=kind-fakeclassic-kind
node=fakeclassic-kind-control-plane
namespace=observability
kube() { kubectl --context "$context" --request-timeout=10s "$@"; }

# This deliberately trusts the CA served on the local, private Docker bridge
# at bootstrap. Never run this against a kubeconfig for a remote cluster.
server=$(kube config view --minify -o jsonpath='{.clusters[0].cluster.server}')
if [[ "$server" != https://127.0.0.1:6443 ]]; then
  echo 'Run on fakeclassic with its loopback kubeconfig.' >&2
  exit 1
fi
node_ip=$(kube get node "$node" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
if [[ ! "$node_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo 'Expected one IPv4 address on the Kind node.' >&2
  exit 1
fi

umask 077
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
openssl s_client -connect "$node_ip:10250" -servername "$node" -showcerts </dev/null > "$scratch/chain" 2> "$scratch/tls.log"
awk '/BEGIN CERTIFICATE/{++n} n==2{print} /END CERTIFICATE/ && n==2{exit}' "$scratch/chain" > "$scratch/ca.crt"
openssl x509 -in "$scratch/ca.crt" -noout -ext basicConstraints | grep -q 'CA:TRUE'
openssl s_client -connect "$node_ip:10250" -servername "$node" -CAfile "$scratch/ca.crt" \
  -verify_hostname "$node" -verify_return_error </dev/null >/dev/null 2> "$scratch/tls.log" || {
  printf 'Failed to verify kubelet TLS for %s\n' "$node" >&2
  exit 1
}

kube create namespace "$namespace" --dry-run=client -o yaml | kube apply --server-side -f -
kube -n "$namespace" create configmap kubelet-serving-ca --from-file=ca.crt="$scratch/ca.crt" \
  --dry-run=client -o yaml | kube apply --server-side -f -
