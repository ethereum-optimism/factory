#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

SBOM_PATH="$WORK/tool.spdx.json"
METADATA_PATH="$WORK/metadata.json"
IMAGE_DIGEST="sha256:$(printf 'a%.0s' $(seq 1 64))"
printf '{"spdxVersion":"SPDX-2.3","packages":[],"relationships":[]}\n' > "$SBOM_PATH"

env \
  IMAGE_NAME="us-docker.pkg.dev/example/images/tool" \
  IMAGE_DIGEST="$IMAGE_DIGEST" \
  SBOM_PATH="$SBOM_PATH" \
  METADATA_PATH="$METADATA_PATH" \
  RUN_ID=12345 \
  RUN_ATTEMPT=2 \
  REPOSITORY=ethereum-optimism/example \
  SERVER_URL=https://github.com \
  bash "$SCRIPT_DIR/write-sbom-metadata.sh"

expected_sha="$(shasum -a 256 "$SBOM_PATH" | awk '{print $1}')"
jq -e \
  --arg image "us-docker.pkg.dev/example/images/tool" \
  --arg digest "$IMAGE_DIGEST" \
  --arg sha "$expected_sha" \
  '.schemaVersion == 1
   and .workflow.repository == "ethereum-optimism/example"
   and .workflow.runId == "12345"
   and .workflow.runAttempt == "2"
   and .workflow.runUrl == "https://github.com/ethereum-optimism/example/actions/runs/12345"
   and .subject.name == $image
   and .subject.digest == $digest
   and .sbom.file == "tool.spdx.json"
   and .sbom.mediaType == "application/spdx+json"
   and .sbom.packageCount == 0
   and .sbom.fileCount == 0
   and .sbom.relationshipCount == 0
   and .sbom.sha256 == $sha' "$METADATA_PATH" >/dev/null

if env \
  IMAGE_NAME="us-docker.pkg.dev/example/images/tool" \
  IMAGE_DIGEST=sha256:invalid \
  SBOM_PATH="$SBOM_PATH" \
  METADATA_PATH="$METADATA_PATH" \
  RUN_ID=12345 \
  RUN_ATTEMPT=2 \
  REPOSITORY=ethereum-optimism/example \
  SERVER_URL=https://github.com \
  bash "$SCRIPT_DIR/write-sbom-metadata.sh" >/dev/null 2>&1; then
  echo "FAIL: invalid image digest was accepted" >&2
  exit 1
fi

printf '{"spdxVersion":"SPDX-2.3"}\n' > "$SBOM_PATH"
if env \
  IMAGE_NAME="us-docker.pkg.dev/example/images/tool" \
  IMAGE_DIGEST="$IMAGE_DIGEST" \
  SBOM_PATH="$SBOM_PATH" \
  METADATA_PATH="$METADATA_PATH" \
  RUN_ID=12345 \
  RUN_ATTEMPT=2 \
  REPOSITORY=ethereum-optimism/example \
  SERVER_URL=https://github.com \
  bash "$SCRIPT_DIR/write-sbom-metadata.sh" >/dev/null 2>&1; then
  echo "FAIL: incomplete SPDX structure was accepted" >&2
  exit 1
fi

echo "SBOM metadata tests passed"
