#!/usr/bin/env bash
# Fails unless the apko binary in the sandbox image reports the same GitVersion as the installed binary.
set -euo pipefail

expected="$("$APKO_BIN" version | awk '$1 == "GitVersion:" { print $2 }')"
sandbox_output="$(docker run --rm --network none \
  --entrypoint /usr/bin/apko \
  -v "${APKO_BIN}:/usr/bin/apko:ro" \
  "$APKO_SANDBOX" version)"
printf '%s\n' "$sandbox_output"
actual="$(printf '%s\n' "$sandbox_output" | awk '$1 == "GitVersion:" { print $2 }')"
if [ -z "$expected" ] || [ "$actual" != "$expected" ]; then
  echo "::error::apko in the sandbox reports GitVersion '${actual}', expected '${expected}'" >&2
  exit 1
fi
