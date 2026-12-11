#!/usr/bin/env bash
# Tests the docker and apko arguments that apko-build.sh builds, using a stub docker.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
BUILD="$SCRIPT_DIR/apko-build.sh"
TEST_DIR=$(mktemp -d)

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

mkdir -p "$TEST_DIR/stub" "$TEST_DIR/ws/apko" "$TEST_DIR/root"
cat > "$TEST_DIR/stub/docker" <<'STUB'
#!/usr/bin/env bash
{
  printf 'ARGV'
  for arg in "$@"; do printf ' [%s]' "$arg"; done
  printf ' HTTP_AUTH=%s\n' "${HTTP_AUTH:-unset}"
} >> "$STUB_LOG"
for arg in "$@"; do
  case "$arg" in
    *image.tar) : > "$arg" ;;
  esac
done
if [ "$1" = load ]; then
  echo "Loaded image: local/a:smoke"
fi
STUB
chmod +x "$TEST_DIR/stub/docker"
echo 'contents: {}' > "$TEST_DIR/ws/apko/a.yaml"

# run_build <name> <repositories> [env assignments...]
run_build() {
  local name="$1" repos="$2"
  shift 2
  : > "$TEST_DIR/$name.log"
  env -i PATH="$TEST_DIR/stub:/usr/bin:/bin" STUB_LOG="$TEST_DIR/$name.log" \
    GITHUB_WORKSPACE="$TEST_DIR/ws" GITHUB_ACTION_PATH="$SCRIPT_DIR" \
    APKO_SANDBOX=sb:img APKO_BIN=/bin/true APKO_CONFIG=apko/a.yaml APKO_TAG=local/a:smoke \
    APKO_REPOSITORIES="$repos" APKO_LOCKFILE= APKO_CACHE_DIR= APKO_DIGESTS_DIR= \
    APKO_BUILD_ROOT="$TEST_DIR/root" "$@" \
    bash "$BUILD" > "$TEST_DIR/$name.out" 2>&1 || { cat "$TEST_DIR/$name.out" >&2; fail "$name: build script failed"; }
  sed -E "s#$TEST_DIR#TEST#g; s#apko-build\.[A-Za-z0-9]+#apko-build.X#g" "$TEST_DIR/$name.log"
}

run_argv() {
  grep '^ARGV \[run\]' <<< "$1"
}

# Without authentication the arguments are the ones the build has always used.
plain=$(run_build plain "")
run_argv "$plain" | grep -q -F '[--ignore-signatures]' || fail "plain build lost --ignore-signatures"
run_argv "$plain" | grep -q -F 'HTTP_AUTH=unset' || fail "plain build set HTTP_AUTH"
if run_argv "$plain" | grep -q -F '[-e]'; then fail "plain build passes an -e flag"; fi

# Authenticated, no same-run packages: no signature override, HTTP_AUTH passed by name.
auth_plain=$(run_build auth_plain "" APKO_AUTH_ENABLED=true HTTP_AUTH=basic:apk.example.dev:user:TOKEN)
if run_argv "$auth_plain" | grep -q -F '[--ignore-signatures]'; then fail "authenticated build without packages ignores signatures"; fi
run_argv "$auth_plain" | grep -q -F '[-e] [HTTP_AUTH]' || fail "authenticated build does not pass HTTP_AUTH by name"
run_argv "$auth_plain" | grep -q -F 'HTTP_AUTH=basic:apk.example.dev:user:TOKEN' || fail "authenticated build did not pass the token to docker"
if grep -q 'TOKEN\]' "$TEST_DIR/auth_plain.log"; then fail "the token appears in an argument"; fi

# Authenticated with same-run packages: the signature override is passed.
auth_repo=$(run_build auth_repo "/r/one" APKO_AUTH_ENABLED=true HTTP_AUTH=basic:apk.example.dev:user:TOKEN)
run_argv "$auth_repo" | grep -q -F '[--ignore-signatures]' || fail "authenticated build with packages does not ignore signatures"

# Tarball mode: the archive is copied out and nothing is loaded.
tar_out=$(run_build tarball "" APKO_TARBALL_OUT="$TEST_DIR/out/leg.tar")
if grep -q '^ARGV \[load\]' <<< "$tar_out"; then fail "tarball mode loaded the image"; fi
if grep -q '^ARGV \[tag\]' <<< "$tar_out"; then fail "tarball mode tagged the image"; fi
[ -f "$TEST_DIR/out/leg.tar" ] || fail "tarball mode did not write the archive"

echo "apko-build tests passed"
