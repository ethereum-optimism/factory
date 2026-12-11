#!/usr/bin/env bash
# Tests sbom-check.sh with small SPDX fixtures and staged APKINDEX fixtures.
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

# apkindex <file> <name=version>...: writes an APKINDEX stream and packs it as APKINDEX.tar.gz.
apkindex() {
  local file="$1" spec tmp
  shift
  tmp="$(mktemp -d)"
  for spec in "$@"; do
    printf 'P:%s\nV:%s\n\n' "${spec%%=*}" "${spec#*=}" >> "$tmp/APKINDEX"
  done
  tar -czf "$file" -C "$tmp" APKINDEX
  rm -rf "$tmp"
}

# write_repos: the staged repository for the stack package, one index per architecture.
write_repos() {
  rm -rf "$TEST_DIR/repos" "$TEST_DIR/sbom"
  mkdir -p "$TEST_DIR/repos/stack/x86_64" "$TEST_DIR/repos/stack/aarch64" "$TEST_DIR/sbom"
  apkindex "$TEST_DIR/repos/stack/x86_64/APKINDEX.tar.gz" stack-pkg=1.2.3-r4 stack-doc=1.2.3-r4
  apkindex "$TEST_DIR/repos/stack/aarch64/APKINDEX.tar.gz" stack-pkg=1.2.3-r4 stack-doc=1.2.3-r4
  spdx "$TEST_DIR/sbom/sbom-amd64.spdx.json" base=1-r0 curl=8.23.0-r4 stack-pkg=1.2.3-r4 stack-doc=1.2.3-r4 proxy-3.6=3.6.3-r2
  spdx "$TEST_DIR/sbom/sbom-arm64.spdx.json" base=1-r0 curl=8.23.0-r4 stack-pkg=1.2.3-r4 stack-doc=1.2.3-r4 proxy-3.6=3.6.3-r2
  index_sbom "$TEST_DIR/sbom/sbom-index.spdx.json"
  echo '[{"arch":"amd64"}]' > "$TEST_DIR/sbom/sbom-referrers.json"
}

# index_sbom <file>: the shape of apko's index SBOM. It names the index, one image
# per architecture and the OS, and no APK packages.
index_sbom() {
  jq -n '{spdxVersion: "SPDX-2.3", packages: [
    {name: "registry.invalid/x", versionInfo: "sha256:index"},
    {name: "sha256:aaaaaaaa", versionInfo: "sha256:aaaaaaaa"},
    {name: "sha256:bbbbbbbb", versionInfo: "sha256:bbbbbbbb"},
    {name: "wolfi", versionInfo: "20240101"}]}' > "$1"
}

# run_check <name> <revision package or ""> <repositories> <expect: ok|fail> [message]
run_check() {
  local name="$1" package="$2" repos="$3" expect="$4" message="${5:-}" matrix status=0
  if [ -n "$package" ]; then
    matrix=$(jq -n -c --arg id "$LEG" --arg p "$package" \
      '[{id: $id, image: "curl-v8", package: $p, version: "", version_from_sbom: true}]')
  else
    matrix='[]'
  fi
  rm -f "$TEST_DIR/$name.version"
  env -i PATH="$PATH" SBOM_DIR="$TEST_DIR/sbom" LEG_ID="$LEG" VERSION_OUT="$TEST_DIR/$name.version" \
    REVISION_MATRIX="$matrix" REPOSITORIES="$repos" bash "$CHECK" > "$TEST_DIR/$name.log" 2>&1 || status=$?
  if [ "$expect" = ok ] && [ "$status" -ne 0 ]; then
    cat "$TEST_DIR/$name.log" >&2
    fail "$name: expected success"
  fi
  if [ "$expect" = fail ]; then
    [ "$status" -ne 0 ] || fail "$name: expected failure"
    grep -q -F -- "$message" "$TEST_DIR/$name.log" || { cat "$TEST_DIR/$name.log" >&2; fail "$name: missing message '$message'"; }
  fi
}

REPO="$TEST_DIR/repos/stack"
write_repos
run_check exact curl "" ok
[ "$(cat "$TEST_DIR/exact.version")" = "8.23.0" ] || fail "exact name: version $(cat "$TEST_DIR/exact.version")"

run_check staged_ok "" "$REPO" ok
grep -q 'stack-pkg 1.2.3-r4 matches the staged package in every architecture' "$TEST_DIR/staged_ok.log" || fail "staged package not compared"

write_repos
run_check no_repos "" "" ok

write_repos
run_check shadowed "" "$REPO" ok
spdx "$TEST_DIR/sbom/sbom-arm64.spdx.json" base=1-r0 curl=8.23.0-r4 stack-pkg=1.2.3-r5 stack-doc=1.2.3-r4 proxy-3.6=3.6.3-r2
run_check shadowed "" "$REPO" fail "stack-pkg is '1.2.3-r5' in sbom-arm64.spdx.json, but the staged package is 1.2.3-r4; a registry package may have replaced the local one"

write_repos
spdx "$TEST_DIR/sbom/sbom-amd64.spdx.json" base=1-r0 curl=8.23.0-r4 proxy-3.6=3.6.3-r2
run_check absent_from_sbom "" "$REPO" fail "stack-doc is 'absent' in sbom-amd64.spdx.json"

write_repos
apkindex "$TEST_DIR/repos/stack/aarch64/APKINDEX.tar.gz" stack-pkg=1.2.3-r9 stack-doc=1.2.3-r4
run_check staged_arch_disagree "" "$REPO" fail "staged package stack-pkg has more than one version"

write_repos
rm -rf "$TEST_DIR/repos/empty" && mkdir -p "$TEST_DIR/repos/empty"
run_check no_index "" "$TEST_DIR/repos/empty" fail "no APKINDEX.tar.gz under staged repository"

write_repos
run_check stream_ok 'proxy-{stream}' "" ok
[ "$(cat "$TEST_DIR/stream_ok.version")" = "3.6.3" ] || fail "stream: version $(cat "$TEST_DIR/stream_ok.version")"
spdx "$TEST_DIR/sbom/sbom-arm64.spdx.json" base=1-r0 curl=8.23.0-r4 stack-pkg=1.2.3-r4 stack-doc=1.2.3-r4 proxy-3.6=3.6.4-r0
run_check stream_disagree 'proxy-{stream}' "" fail "architectures disagree on the version of proxy-{stream}: 3.6.3 and 3.6.4"

write_repos
run_check missing libcurl "" fail "package libcurl is not in sbom-amd64.spdx.json"
spdx "$TEST_DIR/sbom/sbom-amd64.spdx.json" base=1-r0 curl=8.23.0-r4 stack-pkg=1.2.3-r4 stack-doc=1.2.3-r4 proxy-3.6=3.6.3-r2 proxy-3.7=3.7.0-r0
run_check several 'proxy-{stream}' "" fail "several packages match proxy-{stream} in sbom-amd64.spdx.json: proxy-3.6,proxy-3.7"

write_repos
rm -f "$TEST_DIR/sbom/sbom-amd64.spdx.json" "$TEST_DIR/sbom/sbom-arm64.spdx.json"
run_check no_spdx curl "" fail "no per-architecture SPDX SBOM"

write_repos
rm -f "$TEST_DIR/sbom/sbom-amd64.spdx.json" "$TEST_DIR/sbom/sbom-arm64.spdx.json"
run_check index_only "" "$REPO" fail "no per-architecture SPDX SBOM"

write_repos
run_check no_revision "" "" ok
[ ! -f "$TEST_DIR/no_revision.version" ] || fail "no revision entry wrote a version"

echo "sbom-check tests passed"
