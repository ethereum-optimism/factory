#!/usr/bin/env bash
set -euo pipefail

: "${IMAGE_NAME:?IMAGE_NAME is required}"
: "${IMAGE_DIGEST:?IMAGE_DIGEST is required}"
: "${SBOM_PATH:?SBOM_PATH is required}"
: "${METADATA_PATH:?METADATA_PATH is required}"
: "${RUN_ID:?RUN_ID is required}"
: "${RUN_ATTEMPT:?RUN_ATTEMPT is required}"
: "${REPOSITORY:?REPOSITORY is required}"
: "${SERVER_URL:?SERVER_URL is required}"

if [[ ! "$IMAGE_DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  echo "::error::invalid published image digest: '$IMAGE_DIGEST'" >&2
  exit 1
fi
if [ ! -s "$SBOM_PATH" ]; then
  echo "::error::SBOM file is missing or empty: '$SBOM_PATH'" >&2
  exit 1
fi

counts="$(jq -er '
  if .spdxVersion == "SPDX-2.3"
     and (.packages | type) == "array"
     and ((has("files") | not) or (.files | type) == "array")
     and ((has("relationships") | not) or (.relationships | type) == "array")
  then [(.packages | length), ((.files // []) | length), ((.relationships // []) | length)] | @tsv
  else error("expected SPDX-2.3 JSON package array and optional file/relationship arrays")
  end
' "$SBOM_PATH")"
IFS=$'\t' read -r package_count file_count relationship_count <<< "$counts"
sbom_sha256="$(sha256sum "$SBOM_PATH" | awk '{print $1}')"
jq -n \
  --arg repository "$REPOSITORY" \
  --arg run_id "$RUN_ID" \
  --arg run_attempt "$RUN_ATTEMPT" \
  --arg run_url "$SERVER_URL/$REPOSITORY/actions/runs/$RUN_ID" \
  --arg image_name "$IMAGE_NAME" \
  --arg image_digest "$IMAGE_DIGEST" \
  --arg sbom_file "$(basename "$SBOM_PATH")" \
  --arg sbom_sha256 "$sbom_sha256" \
  --argjson package_count "$package_count" \
  --argjson file_count "$file_count" \
  --argjson relationship_count "$relationship_count" \
  '{schemaVersion: 1, workflow: {repository: $repository, runId: $run_id, runAttempt: $run_attempt, runUrl: $run_url}, subject: {name: $image_name, digest: $image_digest}, sbom: {file: $sbom_file, mediaType: "application/spdx+json", sha256: $sbom_sha256, packageCount: $package_count, fileCount: $file_count, relationshipCount: $relationship_count}}' \
  > "$METADATA_PATH"
