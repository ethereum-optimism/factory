#!/usr/bin/env bash
set -euo pipefail

repo="${1:?usage: referrers.sh <repository> <digest> [artifact-type]}"
digest="${2:?usage: referrers.sh <repository> <digest> [artifact-type]}"
artifact_type="${3:-}"

if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  echo "::error::invalid subject digest: '$digest'" >&2
  exit 1
fi

host="${repo%%/*}"
path="${repo#*/}"
case "${host%%:*}" in
  localhost|127.0.0.1) scheme=http ;;
  *) scheme=https ;;
esac

is_index() {
  jq -e '(.manifests | type) == "array"' > /dev/null 2>&1 <<< "$1"
}

fetch_referrers() {
  curl -fsS --max-time 30 -H 'Accept: application/vnd.oci.image.index.v1+json' "$@" \
    "${scheme}://${host}/v2/${path}/referrers/${digest}" 2> /dev/null
}

registry_token() {
  crane auth token "$repo" 2> /dev/null | jq -r '.token // .access_token // empty' 2> /dev/null
}

index='{"manifests":[]}'
if body="$(fetch_referrers)" && is_index "$body"; then
  index="$body"
elif token="$(registry_token)" && [ -n "$token" ] && body="$(fetch_referrers -H "Authorization: Bearer ${token}")" && is_index "$body"; then
  index="$body"
elif body="$(crane manifest "${repo}:sha256-${digest#sha256:}" 2> /dev/null)" && is_index "$body"; then
  index="$body"
fi

listed="$(jq -r --arg type "$artifact_type" '.manifests[] | select($type == "" or .artifactType == $type) | .digest' <<< "$index")"
while IFS= read -r referrer; do
  [ -n "$referrer" ] || continue
  if [[ ! "$referrer" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    echo "::error::invalid referrer digest for ${repo}@${digest}: '$referrer'" >&2
    exit 1
  fi
  printf '%s\n' "$referrer"
done <<< "$listed"
