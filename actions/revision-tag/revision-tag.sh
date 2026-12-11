#!/usr/bin/env bash
set -euo pipefail

: "${REVISION_MATRIX:?}" "${IMAGES:?}"
SMOKE_MATRIX="${SMOKE_MATRIX:-[]}"
SMOKE_PASSED_DIR="${SMOKE_PASSED_DIR:-}"

TAG_RE='^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$'

regex_escape() {
  printf '%s' "$1" | sed 's/[][\\.^$*+?(){}|]/\\&/g'
}

not_tagged=0

skip() {
  echo "::warning::revision-tag: $1: not tagged, $2"
  echo "revision-tag: image=$1 action=skipped reason=$2"
  not_tagged=$((not_tagged + 1))
}

problem() {
  echo "::error::$1: $2" >&2
  echo "revision-tag: image=$1 action=failed reason=$2"
  not_tagged=$((not_tagged + 1))
}

smoke_passed() {
  local id="$1" digest="$2" leg file recorded
  while IFS= read -r leg; do
    [ -n "$leg" ] || continue
    file="${SMOKE_PASSED_DIR}/${leg}.txt"
    if [ -z "$SMOKE_PASSED_DIR" ] || [ ! -f "$file" ]; then
      smoke_reason="smoke test ${leg} did not pass"
      return 1
    fi
    recorded="$(tr -d '[:space:]' < "$file")"
    if [ "$recorded" != "$digest" ]; then
      smoke_reason="smoke test ${leg} passed for ${recorded:-no digest}, not for the published digest"
      return 1
    fi
  done < <(jq -r --arg artifact "final-${id}" '.[] | select(.final_artifact == $artifact) | .id' <<< "$SMOKE_MATRIX")
  return 0
}

tag_image() {
  local id="$1" version="$2" suffix="$3" repo="$4" digest="$5"
  local pattern tags tag current previous_tag previous_digest new_tag resolved

  [ -n "$version" ] && [ "$version" != "null" ] || { problem "$id" "no version in the revision matrix"; return 0; }
  [[ ! "$suffix" =~ ^[0-9] ]] || { problem "$id" "suffix '$suffix' must not start with a digit"; return 0; }

  pattern="^$(regex_escape "$version")-r(0|[1-9][0-9]*)$(regex_escape "$suffix")\$"
  tags="$(crane ls "$repo")" || { problem "$id" "could not list the tags of ${repo}"; return 0; }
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
    previous_digest="$(crane digest "${repo}:${previous_tag}")" || { problem "$id" "could not resolve ${repo}:${previous_tag}"; return 0; }
    if [ "$previous_digest" = "$digest" ]; then
      echo "revision-tag: image=$id version=$version previous=${previous_tag}@${previous_digest} action=unchanged tag=${previous_tag}"
      return 0
    fi
  fi

  new_tag="${version}-r$((current + 1))${suffix}"
  [[ "$new_tag" =~ $TAG_RE ]] || { problem "$id" "'$new_tag' is not a valid tag"; return 0; }
  tags="$(crane ls "$repo")" || { problem "$id" "could not list the tags of ${repo}"; return 0; }
  if grep -q -F -x -- "$new_tag" <<< "$tags"; then
    problem "$id" "${repo}:${new_tag} already exists and is never moved"
    return 0
  fi

  crane tag "${repo}@${digest}" "$new_tag" || { problem "$id" "could not tag ${repo}@${digest} as ${new_tag}"; return 0; }
  resolved="$(crane digest "${repo}:${new_tag}")" || { problem "$id" "could not resolve ${repo}:${new_tag}"; return 0; }
  if [ "$resolved" != "$digest" ]; then
    problem "$id" "${repo}:${new_tag} resolves to ${resolved}, not the published digest ${digest}"
    return 0
  fi
  echo "revision-tag: image=$id version=$version previous=${previous_tag}@${previous_digest} action=tagged tag=${new_tag}"
}

count="$(jq -r 'length' <<< "$REVISION_MATRIX")"
if [ "$count" -eq 0 ]; then
  echo "revision-tag: no images set revision_tags"
  exit 0
fi

ids=()
versions=()
suffixes=()
repos=()
bad=()
for ((i = 0; i < count; i++)); do
  id="$(jq -r --argjson i "$i" '.[$i].id' <<< "$REVISION_MATRIX")"
  version="$(jq -r --argjson i "$i" '.[$i].version' <<< "$REVISION_MATRIX")"
  suffix="$(jq -r --argjson i "$i" '.[$i].suffix // ""' <<< "$REVISION_MATRIX")"
  repo="$(jq -r --argjson i "$i" '.[$i] | .registry + "/" + .repository' <<< "$REVISION_MATRIX")"
  from_sbom="$(jq -r --argjson i "$i" '.[$i].version_from_sbom // false' <<< "$REVISION_MATRIX")"
  ids+=("$id")
  suffixes+=("$suffix")
  repos+=("$repo")
  bad+=(0)
  if [ "$from_sbom" = true ]; then
    version_file="${REVISION_VERSIONS_DIR:-}/${id}.txt"
    if [ -z "${REVISION_VERSIONS_DIR:-}" ] || [ ! -f "$version_file" ]; then
      problem "$id" "no version was read from the SBOM at publish"
      bad[i]=1
      versions+=("")
      continue
    fi
    version="$(tr -d '[:space:]' < "$version_file")"
    if [[ ! "${version}-r0${suffix}" =~ $TAG_RE ]]; then
      problem "$id" "SBOM version '$version' does not give a valid tag"
      bad[i]=1
      versions+=("")
      continue
    fi
  fi
  versions+=("$version")
done

for ((i = 0; i < count; i++)); do
  [ "${bad[i]}" = 0 ] || continue
  for ((j = i + 1; j < count; j++)); do
    [ "${bad[j]}" = 0 ] || continue
    if [ "${repos[i]}" = "${repos[j]}" ] && [ "${versions[i]}" = "${versions[j]}" ] && [ "${suffixes[i]}" = "${suffixes[j]}" ]; then
      problem "${ids[i]}" "shares repository ${repos[i]}, version ${versions[i]} and suffix \"${suffixes[i]}\" with ${ids[j]}, so their revision tags would collide"
      problem "${ids[j]}" "shares repository ${repos[j]}, version ${versions[j]} and suffix \"${suffixes[j]}\" with ${ids[i]}, so their revision tags would collide"
      bad[i]=1
      bad[j]=1
    fi
  done
done

for ((i = 0; i < count; i++)); do
  [ "${bad[i]}" = 0 ] || continue
  id="${ids[i]}"
  version="${versions[i]}"
  suffix="${suffixes[i]}"
  repo="${repos[i]}"
  digest="$(jq -r --arg id "$id" '[.[] | select(.id == $id) | .digest] | if length == 1 then .[0] else "" end' <<< "$IMAGES")"

  if [ -z "$digest" ]; then
    skip "$id" "no published digest for this run"
    continue
  fi
  if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    problem "$id" "published digest '$digest' is not a sha256 digest"
    continue
  fi
  smoke_reason=""
  if ! smoke_passed "$id" "$digest"; then
    skip "$id" "$smoke_reason"
    continue
  fi
  tag_image "$id" "$version" "$suffix" "$repo" "$digest"
done

if ((not_tagged > 0)); then
  echo "::error::revision-tag: ${not_tagged} of ${count} images were not tagged" >&2
  exit 1
fi
