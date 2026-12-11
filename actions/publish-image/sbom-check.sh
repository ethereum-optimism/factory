#!/usr/bin/env bash
# Checks the SPDX SBOMs that apko wrote for one publish leg.
#
# Environment:
#   SBOM_DIR          directory with one SPDX JSON file per architecture, plus
#                     sbom-referrers.json, which is ignored.
#   LEG_ID            publish leg id.
#   REVISION_MATRIX   JSON from plan-images revision_matrix (may be "[]").
#   VERSION_OUT       file that receives the revision version when the leg has a
#                     revision entry with version_from_sbom true.
#   NEEDS_RECIPES     JSON object from plan-images: package key to {name,
#                     version}, where version includes the -r<epoch> of the
#                     melange recipe. Empty or "{}" checks nothing.
set -euo pipefail

: "${SBOM_DIR:?}" "${LEG_ID:?}" "${VERSION_OUT:?}"
REVISION_MATRIX="${REVISION_MATRIX:-[]}"
NEEDS_RECIPES="${NEEDS_RECIPES:-}"
if [ -z "$NEEDS_RECIPES" ]; then
  NEEDS_RECIPES='{}'
fi

fail() {
  echo "::error::sbom-check $LEG_ID: $1" >&2
  exit 1
}

spdx_files=()
while IFS= read -r file; do
  [ -n "$file" ] || continue
  if jq -e '(.spdxVersion? // "") != ""' "$file" > /dev/null 2>&1; then
    spdx_files+=("$file")
  fi
done < <(find "$SBOM_DIR" -maxdepth 1 -type f -name '*.json' ! -name 'sbom-referrers.json' | sort)
if [ "${#spdx_files[@]}" -eq 0 ]; then
  fail "no SPDX SBOM in $SBOM_DIR"
fi

# Each recipe package must be in every architecture's SBOM at the recipe version.
while IFS=$'\t' read -r key name version; do
  [ -n "$key" ] || continue
  if [ -z "$name" ] || [ -z "$version" ]; then
    fail "package $key has no melange recipe in the checkout"
  fi
  for file in "${spdx_files[@]}"; do
    found="$(jq -r --arg name "$name" '[.packages[]? | select(.name == $name) | .versionInfo] | unique | join(",")' "$file")"
    if [ "$found" != "$version" ]; then
      fail "package $name is '${found:-absent}' in $(basename "$file"), but the melange recipe builds $version; a registry package may have replaced the local one"
    fi
  done
  echo "sbom-check $LEG_ID: $name $version matches the melange recipe in every architecture"
done < <(jq -r 'to_entries[] | [.key, (.value.name // ""), (.value.version // "")] | @tsv' <<< "$NEEDS_RECIPES")

# The revision version is the APK version of the revision package, without -r<N>.
package="$(jq -r --arg id "$LEG_ID" '[.[] | select(.id == $id and .version_from_sbom == true) | .package][0] // empty' <<< "$REVISION_MATRIX")"
if [ -z "$package" ]; then
  exit 0
fi

pattern="$(jq -r -n --arg p "$package" '
  ($p | split("{stream}")) as $parts
  | if ($parts | length) == 1 then empty
    else "^" + ($parts | map(gsub("(?<c>[.+])"; "\\" + .c)) | join("[0-9]+(\\.[0-9]+)*")) + "$" end')"

version=""
for file in "${spdx_files[@]}"; do
  if [ -n "$pattern" ]; then
    names="$(jq -r --arg re "$pattern" '[.packages[]? | select((.name // "") | test($re)) | .name] | unique | join(",")' "$file")"
  else
    names="$(jq -r --arg name "$package" '[.packages[]? | select(.name == $name) | .name] | unique | join(",")' "$file")"
  fi
  case "$names" in
    "") fail "package $package is not in $(basename "$file")" ;;
    *,*) fail "several packages match $package in $(basename "$file"): $names" ;;
  esac
  file_version="$(jq -r --arg name "$names" '[.packages[]? | select(.name == $name) | .versionInfo] | unique | join(",")' "$file")"
  case "$file_version" in
    "") fail "package $names has no version in $(basename "$file")" ;;
    *,*) fail "package $names has different versions in $(basename "$file"): $file_version" ;;
  esac
  file_version="$(sed -E 's/-r[0-9]+$//' <<< "$file_version")"
  if [ -z "$version" ]; then
    version="$file_version"
    matched="$names"
  elif [ "$version" != "$file_version" ]; then
    fail "architectures disagree on the version of $package: $version and $file_version"
  elif [ "$matched" != "$names" ]; then
    fail "architectures name different packages for $package: $matched and $names"
  fi
done

printf '%s\n' "$version" > "$VERSION_OUT"
echo "sbom-check $LEG_ID: revision version $version from package $matched"
