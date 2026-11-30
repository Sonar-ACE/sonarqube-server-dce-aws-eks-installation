#!/bin/bash
set -euo pipefail
query=$(cat)
cluster=$(jq -er '.cluster' <<< "$query")
region=$(jq -er '.region' <<< "$query")
namespace=$(jq -er '.namespace' <<< "$query")
ingress=$(jq -er '.ingress' <<< "$query")
directory=$(mktemp -d)
trap 'rm -f "$directory/config" "$directory/config.lock"; rmdir "$directory"' EXIT
export AWS_PAGER=''
aws eks update-kubeconfig --name "$cluster" --region "$region" --kubeconfig "$directory/config" >&2
kubectl --kubeconfig "$directory/config" -n "$namespace" wait ingress "$ingress" \
  --for='jsonpath={.status.loadBalancer.ingress[0].hostname}' --timeout=10m >&2
hostname=$(kubectl --kubeconfig "$directory/config" -n "$namespace" get ingress "$ingress" \
  -o 'jsonpath={.status.loadBalancer.ingress[0].hostname}')
test -n "$hostname"
jq -n --arg hostname "$hostname" '{hostname:$hostname}'
