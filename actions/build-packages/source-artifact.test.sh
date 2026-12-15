#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$SCRIPT_DIR/source-artifact.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

expect_ok() {
  local label="$1"
  shift
  if ! "$@" > "$WORK/out" 2>&1; then
    cat "$WORK/out" >&2
    fail "$label: expected success"
  fi
  echo "ok $label"
}

expect_fail() {
  local label="$1" expected="$2"
  shift 2
  if "$@" > "$WORK/out" 2>&1; then
    cat "$WORK/out" >&2
    fail "$label: expected failure"
  fi
  if ! grep -q -- "$expected" "$WORK/out"; then
    cat "$WORK/out" >&2
    fail "$label: expected message containing: $expected"
  fi
  echo "ok $label"
}

for name in "" apk-cache apks-tool apks-tool-x86_64 apk-digests-tool-x86_64 assembled-image final-image pushed-image smoke-passed-image revision-version-image; do
  expect_fail "reserved name '$name'" "reserved" "$SCRIPT" check-name "$name"
done
expect_ok "plain name" "$SCRIPT" check-name source-artifact-selftest
expect_ok "name with apk prefix" "$SCRIPT" check-name apk-source

dir="$WORK/one"
mkdir -p "$dir"
printf 'fixture\n' > "$dir/fixture.txt"
good="$(sha256sum "$dir/fixture.txt" | cut -d' ' -f1)"
wrong="$(printf 'other\n' | sha256sum | cut -d' ' -f1)"

expect_ok "one file with matching sha256" "$SCRIPT" verify "$dir" "$good"
expect_fail "one file with wrong sha256" "sha256 mismatch" "$SCRIPT" verify "$dir" "$wrong"
upper="$(printf '%s' "$good" | tr 'a-f' 'A-F')"
expect_fail "uppercase sha256" "not 64 lowercase hex" "$SCRIPT" verify "$dir" "$upper"
expect_fail "short sha256" "not 64 lowercase hex" "$SCRIPT" verify "$dir" "abc"

printf 'extra\n' > "$dir/.hidden"
expect_fail "two files including a dotfile" "exactly one file" "$SCRIPT" verify "$dir" "$good"

empty="$WORK/empty"
mkdir -p "$empty"
expect_fail "no files" "exactly one file" "$SCRIPT" verify "$empty" "$good"

nested="$WORK/nested"
mkdir -p "$nested/sub"
expect_fail "a directory instead of a file" "exactly one file" "$SCRIPT" verify "$nested" "$good"

expect_fail "missing directory" "exactly one file" "$SCRIPT" verify "$WORK/missing" "$good"

echo "source artifact self-tests passed"
