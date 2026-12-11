#!/usr/bin/env bash
# Tests sbom-check.sh with small SPDX fixtures.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CHECK="$SCRIPT_DIR/sbom-check.sh"
TEST_DIR=$(mktemp -d)
LEG=curl-v8-apko

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

spdx() { # spdx <file> <name=version>...
  local file="$1" spec entries=()
  shift
  for spec in "$@"; do
    entries+=("$(jq -n -c --arg n "${spec%%=*}" --arg v "${spec#*=}" '{name: $n, versionInfo: $v}')")
  done
  printf '%s\n' "${entries[@]}" | jq -s '{spdxVersion: "SPDX-2.3", packages: .}' > "$file"
}

write_sboms() {
  rm -rf "$TEST_DIR/sbom"
  mkdir -p "$TEST_DIR/sbom"
  spdx "$TEST_DIR/sbom/amd64.spdx.json" base=1-r0 curl=8.23.0-r4 stack-pkg=1.2.3-r4 proxy-3.6=3.6.3-r2
  spdx "$TEST_DIR/sbom/arm64.spdx.json" base=1-r0 curl=8.23.0-r4 stack-pkg=1.2.3-r4 proxy-3.6=3.6.3-r5
  echo '[{"arch":"amd64"}]' > "$TEST_DIR/sbom/sbom-referrers.json"
}

# run_check <name> <revision package or ""> <recipes JSON> [expect: ok|fail] [message]
run_check() {
  local name="$1" package="$2" recipes="$3" expect="$4" message="${5:-}" matrix status=0
  if [ -n "$package" ]; then
    matrix=$(jq -n -c --arg id "$LEG" --arg p "$package" \
      '[{id: $id, image: "curl-v8", package: $p, version: "", version_from_sbom: true}]')
  else
    matrix='[]'
  fi
  rm -f "$TEST_DIR/$name.version"
  env -i PATH="$PATH" SBOM_DIR="$TEST_DIR/sbom" LEG_ID="$LEG" VERSION_OUT="$TEST_DIR/$name.version" \
    REVISION_MATRIX="$matrix" NEEDS_RECIPES="$recipes" bash "$CHECK" > "$TEST_DIR/$name.log" 2>&1 || status=$?
  if [ "$expect" = ok ] && [ "$status" -ne 0 ]; then
    cat "$TEST_DIR/$name.log" >&2
    fail "$name: expected success"
  fi
  if [ "$expect" = fail ]; then
    [ "$status" -ne 0 ] || fail "$name: expected failure"
    grep -q -F -- "$message" "$TEST_DIR/$name.log" || { cat "$TEST_DIR/$name.log" >&2; fail "$name: missing message '$message'"; }
  fi
}

write_sboms
run_check exact curl "{}" ok
[ "$(cat "$TEST_DIR/exact.version")" = "8.23.0" ] || fail "exact name: version $(cat "$TEST_DIR/exact.version")"

run_check stream_rev_only 'proxy-{stream}' "{}" ok
[ "$(cat "$TEST_DIR/stream_rev_only.version")" = "3.6.3" ] || fail "stream: version $(cat "$TEST_DIR/stream_rev_only.version")"
spdx "$TEST_DIR/sbom/arm64.spdx.json" base=1-r0 curl=8.23.0-r4 stack-pkg=1.2.3-r4 proxy-3.6=3.6.4-r0
run_check stream_disagree 'proxy-{stream}' "{}" fail "architectures disagree on the version of proxy-{stream}: 3.6.3 and 3.6.4"

write_sboms
run_check missing libcurl "{}" fail "package libcurl is not in amd64.spdx.json"
spdx "$TEST_DIR/sbom/amd64.spdx.json" base=1-r0 curl=8.23.0-r4 stack-pkg=1.2.3-r4 proxy-3.6=3.6.3-r2 proxy-3.7=3.7.0-r0
run_check several 'proxy-{stream}' "{}" fail "several packages match proxy-{stream} in amd64.spdx.json: proxy-3.6,proxy-3.7"

write_sboms
run_check recipe_ok "" '{"stack":{"name":"stack-pkg","version":"1.2.3-r4"}}' ok
run_check recipe_shadowed "" '{"stack":{"name":"stack-pkg","version":"1.2.3-r5"}}' fail "a registry package may have replaced the local one"
run_check recipe_absent "" '{"stack":{"name":"other","version":"1.0-r0"}}' fail "package other is 'absent'"
run_check recipe_missing "" '{"stack":null}' fail "package stack has no melange recipe in the checkout"

write_sboms
rm -f "$TEST_DIR/sbom/amd64.spdx.json" "$TEST_DIR/sbom/arm64.spdx.json"
run_check no_spdx curl "{}" fail "no SPDX SBOM"

write_sboms
run_check no_revision "" "{}" ok
[ ! -f "$TEST_DIR/no_revision.version" ] || fail "no revision entry wrote a version"

echo "sbom-check tests passed"
