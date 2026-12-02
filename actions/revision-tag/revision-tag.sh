#!/usr/bin/env bash
set -euo pipefail

: "${REVISION_MATRIX:?}" "${IMAGES:?}"

TAG_RE='^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$'

regex_escape() {
  printf '%s' "$1" | sed 's/[][\\.^$*+?(){}|]/\\&/g'
}

fail() {
  echo "::error::$*" >&2
  exit 1
}

count="$(jq -r 'length' <<< "$REVISION_MATRIX")"
if [ "$count" -eq 0 ]; then
  echo "revision-tag: no images set revision_tags"
  exit 0
fi

for ((i = 0; i < count; i++)); do
  id="$(jq -r --argjson i "$i" '.[$i].id' <<< "$REVISION_MATRIX")"
  version="$(jq -r --argjson i "$i" '.[$i].version' <<< "$REVISION_MATRIX")"
  suffix="$(jq -r --argjson i "$i" '.[$i].suffix // ""' <<< "$REVISION_MATRIX")"
  repo="$(jq -r --argjson i "$i" '.[$i] | .registry + "/" + .repository' <<< "$REVISION_MATRIX")"
  digest="$(jq -r --arg id "$id" '[.[] | select(.id == $id) | .digest] | if length == 1 then .[0] else "" end' <<< "$IMAGES")"

  [ -n "$version" ] && [ "$version" != "null" ] || fail "$id: no version in the revision matrix"
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || fail "$id: no published digest for this run"
  [[ ! "$suffix" =~ ^[0-9] ]] || fail "$id: suffix '$suffix' must not start with a digit"

  pattern="^$(regex_escape "$version")-r(0|[1-9][0-9]*)$(regex_escape "$suffix")\$"
  tags="$(crane ls "$repo")"
  current=-1
  while IFS= read -r tag; do
    if [[ "$tag" =~ $pattern ]] && ((BASH_REMATCH[1] > current)); then
      current="${BASH_REMATCH[1]}"
    fi
  done <<< "$tags"

  previous_tag="none"
  previous_digest="none"
  if ((current >= 0)); then
    previous_tag="${version}-r${current}${suffix}"
    previous_digest="$(crane digest "${repo}:${previous_tag}")"
    if [ "$previous_digest" = "$digest" ]; then
      echo "revision-tag: image=$id version=$version previous=${previous_tag}@${previous_digest} action=unchanged tag=${previous_tag}"
      continue
    fi
  fi

  new_tag="${version}-r$((current + 1))${suffix}"
  [[ "$new_tag" =~ $TAG_RE ]] || fail "$id: '$new_tag' is not a valid tag"
  tags="$(crane ls "$repo")"
  if grep -q -F -x -- "$new_tag" <<< "$tags"; then
    fail "$id: ${repo}:${new_tag} already exists and is never moved"
  fi

  crane tag "${repo}@${digest}" "$new_tag"
  resolved="$(crane digest "${repo}:${new_tag}")"
  if [ "$resolved" != "$digest" ]; then
    fail "$id: ${repo}:${new_tag} resolves to ${resolved}, not the published digest ${digest}"
  fi
  echo "revision-tag: image=$id version=$version previous=${previous_tag}@${previous_digest} action=tagged tag=${new_tag}"
done
