#!/bin/bash
set -euo pipefail

fail() {
  echo "Search upgrade preparation failed: $*" >&2
  exit 1
}

es_major() {
  local version=$1
  if [[ ! "$version" =~ ^([0-9]{4})\.([0-9]+)(\.[0-9]+)*$ ]]; then
    fail "Cannot determine Elasticsearch compatibility for version '$version'."
  fi
  local year=$((10#${BASH_REMATCH[1]}))
  local month=$((10#${BASH_REMATCH[2]}))
  if (( year < 2025 )); then
    fail "Unsupported search version '$version'; review its upgrade requirements."
  elif (( year > 2026 || (year == 2026 && month >= 4) )); then
    echo 9
  else
    echo 8
  fi
}

target_major=$(es_major "$SEARCH_TARGET_APP_VERSION")
directory=$(mktemp -d)
trap 'rm -f "$directory/config" "$directory/config.lock"; rmdir "$directory"' EXIT
export AWS_PAGER=''
export KUBECONFIG="$directory/config"
aws eks update-kubeconfig --name "$SEARCH_CLUSTER" --region "$SEARCH_REGION" \
  --kubeconfig "$KUBECONFIG" >&2

releases=$(helm list --namespace "$SEARCH_NAMESPACE" --all --output json \
  --filter "^${SEARCH_RELEASE}$")
release_count=$(jq -er 'length' <<< "$releases")
if [[ "$release_count" == 0 ]]; then
  echo "No existing SonarQube release; search preparation is unnecessary for a fresh install."
  exit 0
fi
[[ "$release_count" == 1 ]] || fail "Expected exactly one SonarQube release."
release_status=$(jq -er '.[0].status' <<< "$releases")
case "$release_status" in
  deployed|failed) ;;
  *) fail "Release status is '$release_status'; resolve the pending Helm operation first." ;;
esac
current_chart=$(jq -er '.[0].chart | select(startswith("sonarqube-dce-")) | ltrimstr("sonarqube-dce-")' <<< "$releases")

search_name="${SEARCH_FULLNAME}-search"
search=$(kubectl -n "$SEARCH_NAMESPACE" get statefulset "$search_name" -o json)
image=$(jq -er '.spec.template.spec.containers | map(select(.name == "sonarqube-dce-search")) |
  if length == 1 then .[0].image else error("Expected one search container") end' <<< "$search")
[[ "$image" =~ :([0-9]{4}\.[0-9]+(\.[0-9]+)*)-datacenter-search$ ]] ||
  fail "Cannot infer Elasticsearch compatibility from custom search image '$image'."
current_version=${BASH_REMATCH[1]}
current_major=$(es_major "$current_version")

if (( target_major < current_major )); then
  fail "An in-place Elasticsearch $current_major to $target_major downgrade is unsupported."
elif (( target_major == current_major )); then
  echo "Search already uses Elasticsearch $current_major; no scale-down is needed."
  exit 0
fi

chart_app_version=$(jq -er '.[0].app_version' <<< "$releases")
[[ "$(es_major "$chart_app_version")" == "$current_major" ]] ||
  fail "The recorded chart and live search image use different Elasticsearch majors; resolve the partial Helm upgrade first."
jq -e '(.spec.persistentVolumeClaimRetentionPolicy.whenScaled // "Retain") == "Retain"' \
  <<< "$search" >/dev/null || fail "Search PVCs must be retained when scaled down."
selector=$(jq -er '.spec.selector.matchLabels | to_entries |
  map("\(.key)=\(.value)") | join(",") | select(length > 0)' <<< "$search")
replicas=$(jq -er '.spec.replicas' <<< "$search")
echo "Preparing Elasticsearch $current_major to $target_major upgrade: stopping search with current chart $current_chart. Application downtime begins."
if [[ "$replicas" != 0 ]]; then
  helm upgrade "$SEARCH_RELEASE" sonarqube-dce \
    --repo https://SonarSource.github.io/helm-chart-sonarqube \
    --version "$current_chart" --namespace "$SEARCH_NAMESPACE" \
    --reuse-values --set searchNodes.replicaCount=0 \
    --wait=false --timeout 10m --history-max 0
fi

search=$(kubectl -n "$SEARCH_NAMESPACE" get statefulset "$search_name" -o json)
jq -e --arg image "$image" '.spec.replicas == 0 and
  any(.spec.template.spec.containers[]; .name == "sonarqube-dce-search" and .image == $image)' \
  <<< "$search" >/dev/null || fail "Search must stop without changing its image."

pods=$(kubectl -n "$SEARCH_NAMESPACE" get pods -l "$selector" -o json)
if [[ "$(jq -er '.items | length' <<< "$pods")" != 0 ]]; then
  kubectl -n "$SEARCH_NAMESPACE" wait --for=delete pod -l "$selector" --timeout=10m
fi
pods=$(kubectl -n "$SEARCH_NAMESPACE" get pods -l "$selector" -o json)
jq -e '.items | length == 0' <<< "$pods" >/dev/null ||
  fail "Old search pods still exist; refusing to proceed with the target chart."
echo "Old search pods are gone and PVCs retained. Terraform can now upgrade the chart and restore search."
