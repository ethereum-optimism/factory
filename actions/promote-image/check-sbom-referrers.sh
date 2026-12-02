#!/usr/bin/env bash
set -euo pipefail

: "${IMAGE:?}" "${DIGEST:?}"
EXPECTED_PURL="${EXPECTED_PURL:-}"
SBOM_TYPE="application/spdx+json"

fail() {
  echo "::error::$*" >&2
  exit 1
}

platforms="$(crane manifest "${IMAGE}@${DIGEST}" | jq -r '.manifests[]?.digest')"
[ -n "$platforms" ] || platforms="$DIGEST"

while IFS= read -r platform; do
  [ -n "$platform" ] || continue
  referrers="$(bash "$(dirname "${BASH_SOURCE[0]}")/referrers.sh" "$IMAGE" "$platform")"
  sboms=0
  while IFS= read -r referrer; do
    [ -n "$referrer" ] || continue
    manifest="$(crane manifest "${IMAGE}@${referrer}")"
    [ "$(jq -r '.artifactType // empty' <<< "$manifest")" = "$SBOM_TYPE" ] || continue
    [ "$(jq -r '.subject.digest // empty' <<< "$manifest")" = "$platform" ] \
      || fail "${IMAGE}@${referrer} does not refer to ${platform}"
    layers="$(jq -r --arg type "$SBOM_TYPE" '.layers[] | select(.mediaType == $type) | .digest' <<< "$manifest")"
    [ "$(grep -c . <<< "$layers")" -eq 1 ] \
      || fail "${IMAGE}@${referrer} does not have exactly one ${SBOM_TYPE} layer"
    sbom="$(crane blob "${IMAGE}@${layers}")"
    jq -e '(.spdxVersion | startswith("SPDX-")) and (.packages | length > 0)' > /dev/null <<< "$sbom" \
      || fail "${IMAGE}@${layers} is not an SPDX document with packages"
    if [ -n "$EXPECTED_PURL" ]; then
      purls="$(jq -r '.packages[].externalRefs[]? | select(.referenceType == "purl") | .referenceLocator' <<< "$sbom")"
      grep -q -F "$EXPECTED_PURL" <<< "$purls" \
        || fail "SBOM ${referrer} of ${platform} has no ${EXPECTED_PURL} purl"
    fi
    sboms=$((sboms + 1))
    echo "SBOM ${referrer} refers to ${platform}"
  done <<< "$referrers"
  [ "$sboms" -gt 0 ] || fail "${IMAGE}@${platform} has no ${SBOM_TYPE} referrer"
done <<< "$platforms"
