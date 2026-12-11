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

apk_pkg() { # apk_pkg <name> <version>: an installed APK package, as apko writes it.
  jq -n -c --arg n "$1" --arg v "$2" '{name: $n, versionInfo: $v, externalRefs: [{referenceCategory: "PACKAGE-MANAGER", referenceType: "purl", referenceLocator: ("pkg:apk/wolfi/" + $n + "@" + $v + "?arch=x86_64")}]}'
}

source_pkg() { # source_pkg <name> <version> [purl]: a package recorded inside an APK SBOM; no purl omits externalRefs.
  jq -n -c --arg n "$1" --arg v "$2" --arg p "${3:-}" '{name: $n, versionInfo: $v} + (if $p == "" then {} else {externalRefs: [{referenceCategory: "PACKAGE-MANAGER", referenceType: "purl", referenceLocator: $p}]} end)'
}

spdx() { # spdx <file> <name=version>...
  local file="$1" spec entries=()
  shift
  for spec in "$@"; do
    entries+=("$(apk_pkg "${spec%%=*}" "${spec#*=}")")
  done
  printf '%s\n' "${entries[@]}" | jq -s '{spdxVersion: "SPDX-2.3", packages: .}' > "$file"
}

spdx_mixed() { # spdx_mixed <file> <package object>...
  local file="$1"
  shift
  printf '%s\n' "$@" | jq -s '{spdxVersion: "SPDX-2.3", packages: .}' > "$file"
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

write_repos
spdx_mixed "$TEST_DIR/sbom/sbom-amd64.spdx.json" "$(apk_pkg curl 8.23.0-r4)" "$(source_pkg curl curl-8_23_0 pkg:github/curl/curl@curl-8_23_0)" "$(apk_pkg proxy-3.6 3.6.3-r2)"
spdx_mixed "$TEST_DIR/sbom/sbom-arm64.spdx.json" "$(apk_pkg curl 8.23.0-r4)" "$(source_pkg curl curl-8_23_0 pkg:github/curl/curl@curl-8_23_0)"
run_check revision_github_source curl "" ok
[ "$(cat "$TEST_DIR/revision_github_source.version")" = "8.23.0" ] || fail "github source: version $(cat "$TEST_DIR/revision_github_source.version")"

write_repos
spdx_mixed "$TEST_DIR/sbom/sbom-amd64.spdx.json" "$(apk_pkg curl 8.23.0-r4)" "$(source_pkg curl 8.99.0 pkg:generic/curl@8.99.0)"
spdx_mixed "$TEST_DIR/sbom/sbom-arm64.spdx.json" "$(apk_pkg curl 8.23.0-r4)" "$(source_pkg curl 8.99.0)"
run_check revision_generic_and_bare curl "" ok
[ "$(cat "$TEST_DIR/revision_generic_and_bare.version")" = "8.23.0" ] || fail "generic and bare: version $(cat "$TEST_DIR/revision_generic_and_bare.version")"

write_repos
spdx_mixed "$TEST_DIR/sbom/sbom-amd64.spdx.json" "$(apk_pkg proxy-3.6 3.6.3-r2)" "$(source_pkg proxy-3.6 v3.6.9 pkg:github/example/proxy@v3.6.9)"
spdx_mixed "$TEST_DIR/sbom/sbom-arm64.spdx.json" "$(apk_pkg proxy-3.6 3.6.3-r2)" "$(source_pkg proxy-3.6 v3.6.9 pkg:github/example/proxy@v3.6.9)"
run_check revision_stream_github_source 'proxy-{stream}' "" ok
[ "$(cat "$TEST_DIR/revision_stream_github_source.version")" = "3.6.3" ] || fail "stream github source: version $(cat "$TEST_DIR/revision_stream_github_source.version")"

write_repos
spdx_mixed "$TEST_DIR/sbom/sbom-amd64.spdx.json" "$(apk_pkg curl 8.23.0-r4)" "$(apk_pkg curl 8.24.0-r0)"
spdx_mixed "$TEST_DIR/sbom/sbom-arm64.spdx.json" "$(apk_pkg curl 8.23.0-r4)"
run_check two_apk_versions curl "" fail "package curl has different versions in sbom-amd64.spdx.json: 8.23.0-r4,8.24.0-r0"

write_repos
spdx_mixed "$TEST_DIR/sbom/sbom-amd64.spdx.json" "$(apk_pkg base 1-r0)" "$(source_pkg curl curl-8_23_0 pkg:github/curl/curl@curl-8_23_0)" "$(apk_pkg proxy-3.6 3.6.3-r2)"
spdx_mixed "$TEST_DIR/sbom/sbom-arm64.spdx.json" "$(apk_pkg base 1-r0)" "$(source_pkg curl curl-8_23_0 pkg:github/curl/curl@curl-8_23_0)"
run_check only_source_for_package curl "" fail "package curl is not in sbom-amd64.spdx.json"

write_repos
stack_sbom() { # stack_sbom <file> <stack-pkg source version>
  spdx_mixed "$1" "$(apk_pkg base 1-r0)" "$(apk_pkg stack-pkg 1.2.3-r4)" "$(apk_pkg stack-doc 1.2.3-r4)" "$(source_pkg stack-pkg "$2" pkg:github/example/stack-pkg@"$2")" "$(source_pkg stack-doc 9.9.9)" "$(source_pkg stack-pkg 7.7.7)"
}
stack_sbom "$TEST_DIR/sbom/sbom-amd64.spdx.json" 2.0.0
stack_sbom "$TEST_DIR/sbom/sbom-arm64.spdx.json" 2.0.1
run_check staged_source_packages "" "$REPO" ok
grep -q 'stack-pkg 1.2.3-r4 matches the staged package in every architecture' "$TEST_DIR/staged_source_packages.log" || fail "staged source packages not compared against APK packages"

write_repos
spdx_mixed "$TEST_DIR/sbom/sbom-amd64.spdx.json" "$(apk_pkg base 1-r0)" "$(apk_pkg stack-pkg 1.2.3-r4)" "$(source_pkg stack-doc 1.2.3-r4 pkg:github/example/stack-doc@1.2.3-r4)" "$(apk_pkg proxy-3.6 3.6.3-r2)"
spdx_mixed "$TEST_DIR/sbom/sbom-arm64.spdx.json" "$(apk_pkg base 1-r0)" "$(apk_pkg stack-pkg 1.2.3-r4)" "$(apk_pkg stack-doc 1.2.3-r4)" "$(apk_pkg proxy-3.6 3.6.3-r2)"
run_check staged_only_source_match "" "$REPO" fail "stack-doc is 'absent' in sbom-amd64.spdx.json"

echo "sbom-check tests passed"
