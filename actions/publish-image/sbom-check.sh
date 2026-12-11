#!/usr/bin/env bash
# Checks the SPDX SBOMs that apko wrote for one publish leg.
#
# Environment:
#   SBOM_DIR          directory with sbom-<arch>.spdx.json per architecture, plus
#                     sbom-index.spdx.json and sbom-referrers.json, which are not checked.
#   LEG_ID            publish leg id.
#   REPOSITORIES      comma-separated APK repository directories staged for the
#                     leg (stage-packages output). Each holds <arch>/APKINDEX.tar.gz.
#                     Empty when the leg installs no same-run package.
#   REVISION_MATRIX   JSON from plan-images revision_matrix (may be "[]").
#   VERSION_OUT       file that receives the revision version when the leg has a
#                     revision entry with version_from_sbom true.
set -euo pipefail

: "${SBOM_DIR:?}" "${LEG_ID:?}" "${VERSION_OUT:?}"
REVISION_MATRIX="${REVISION_MATRIX:-[]}"
REPOSITORIES="${REPOSITORIES:-}"

APK_JQ='def apk: [.packages[]? as $p | [$p.externalRefs[]? | select(.referenceType == "purl" and ((.referenceLocator // "") | startswith("pkg:apk/")))][0] as $ref | select($ref != null) | ($ref.referenceLocator | split("?")[0] | split("/") | last | split("@")) as $nv | {name: ($nv[0] | ascii_downcase), version: ($nv[1] // $p.versionInfo)}];'

fail() {
  echo "::error::sbom-check $LEG_ID: $1" >&2
  exit 1
}

# apko writes one SPDX file per architecture, sbom-<arch>.spdx.json. The index
# SBOM of a multi-architecture publish lists no APK packages and is not checked.
spdx_files=()
while IFS= read -r file; do
  [ -n "$file" ] || continue
  if jq -e '(.spdxVersion? // "") != ""' "$file" > /dev/null 2>&1; then
    spdx_files+=("$file")
  fi
done < <(find "$SBOM_DIR" -maxdepth 1 -type f -name 'sbom-*.spdx.json' ! -name 'sbom-index.spdx.json' | sort)
if [ "${#spdx_files[@]}" -eq 0 ]; then
  fail "no per-architecture SPDX SBOM (sbom-<arch>.spdx.json) in $SBOM_DIR"
fi

# Every package staged for this leg must be in every architecture's SBOM at the staged version.
staged="$(mktemp)"
trap 'rm -f "$staged"' EXIT
if [ -n "$REPOSITORIES" ]; then
  IFS=',' read -ra repos <<< "$REPOSITORIES"
  for repo in "${repos[@]}"; do
    [ -n "$repo" ] || continue
    indexes=("$repo"/*/APKINDEX.tar.gz)
    [ -f "${indexes[0]}" ] || fail "no APKINDEX.tar.gz under staged repository $repo"
    for index in "${indexes[@]}"; do
      tar -xzOf "$index" APKINDEX | awk -F: '/^P:/ {p=substr($0, 3)} /^V:/ {v=substr($0, 3)} /^$/ {if (p != "") print p "\t" v; p=""; v=""} END {if (p != "") print p "\t" v}' >> "$staged"
    done
  done
fi

while IFS=$'\t' read -r name version; do
  [ -n "$name" ] || continue
  if [ "$(awk -F'\t' -v n="$name" '$1 == n && $2 != v {print; exit}' v="$version" "$staged")" != "" ]; then
    fail "staged package $name has more than one version"
  fi
  for file in "${spdx_files[@]}"; do
    found="$(jq -r --arg name "$name" "$APK_JQ"'[apk[] | select(.name == ($name | ascii_downcase)) | .version] | unique | join(",")' "$file")"
    if [ "$found" != "$version" ]; then
      fail "package $name is '${found:-absent}' in $(basename "$file"), but the staged package is $version; a registry package may have replaced the local one"
    fi
  done
  echo "sbom-check $LEG_ID: $name $version matches the staged package in every architecture"
done < <(sort -u "$staged")

# The revision version is the APK version of the revision package, without -r<N>.
package="$(jq -r --arg id "$LEG_ID" '[.[] | select(.id == $id and .version_from_sbom == true) | .package][0] // empty' <<< "$REVISION_MATRIX")"
if [ -z "$package" ]; then
  exit 0
fi

pattern="$(jq -r -n --arg p "$package" '
  ($p | ascii_downcase | split("{stream}")) as $parts
  | if ($parts | length) == 1 then empty
    else "^" + ($parts | map(gsub("(?<c>[.+])"; "\\" + .c)) | join("[0-9]+(\\.[0-9]+)*")) + "$" end')"

version=""
for file in "${spdx_files[@]}"; do
  if [ -n "$pattern" ]; then
    names="$(jq -r --arg re "$pattern" "$APK_JQ"'[apk[] | select(.name | test($re)) | .name] | unique | join(",")' "$file")"
  else
    names="$(jq -r --arg name "$package" "$APK_JQ"'[apk[] | select(.name == ($name | ascii_downcase)) | .name] | unique | join(",")' "$file")"
  fi
  case "$names" in
    "") fail "package $package is not in $(basename "$file")" ;;
    *,*) fail "several packages match $package in $(basename "$file"): $names" ;;
  esac
  file_version="$(jq -r --arg name "$names" "$APK_JQ"'[apk[] | select(.name == $name) | .version] | unique | join(",")' "$file")"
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
