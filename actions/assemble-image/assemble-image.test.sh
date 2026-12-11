#!/usr/bin/env bash
# Runs the "Build image with apko" step of action.yml with stub chainctl and
# docker, and checks that the Chainguard token reaches only the docker process,
# that it is masked, and that the archive path is passed through.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ACTION_DIR="$ROOT/actions/assemble-image"
WORK="$(mktemp -d)"
TOKEN=TOKEN-fixture-456
HOST=apk.example.dev

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

mkdir -p "$WORK/stub" "$WORK/ws/apko" "$WORK/root"
echo 'contents: {}' > "$WORK/ws/apko/a.yaml"

cat > "$WORK/stub/chainctl" <<'STUB'
#!/usr/bin/env bash
echo "CHAINCTL $*" >> "$STUB_LOG"
if [ "$1 $2" = "auth token" ]; then
  echo "$TOKEN_FIXTURE"
fi
STUB

cat > "$WORK/stub/docker" <<'STUB'
#!/usr/bin/env bash
{
  printf 'DOCKER'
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
chmod +x "$WORK/stub"/*

yq -r '.runs.steps[] | select(.name == "Build image with apko") | .run' "$ACTION_DIR/action.yml" > "$WORK/build-step.sh"
[ -s "$WORK/build-step.sh" ] || fail "build step not found"
yq -r '.runs.steps[] | select(.name == "Log out of chainctl") | .run' "$ACTION_DIR/action.yml" | grep -q 'install-chainctl/logout.sh' \
  || fail "logout step missing"

AUTH="{\"host\":\"$HOST\",\"path_prefix\":\"/org/\",\"redirect_hosts\":[],\"identity\":\"abc/def\"}"
: > "$WORK/log"
: > "$WORK/github-output"
env -i PATH="$WORK/stub:/usr/bin:/bin" STUB_LOG="$WORK/log" TOKEN_FIXTURE="$TOKEN" CHAINCTL="$WORK/stub/chainctl" \
  GITHUB_ACTION_PATH="$ACTION_DIR" GITHUB_WORKSPACE="$WORK/ws" GITHUB_OUTPUT="$WORK/github-output" \
  ACTIONS_ID_TOKEN_REQUEST_URL=https://oidc.invalid/token \
  APKO_SANDBOX=sb:img APKO_BIN=/bin/true APKO_CONFIG=apko/a.yaml APKO_TAG=local/a:smoke \
  APKO_REPOSITORIES= APK_AUTH="$AUTH" APKO_TARBALL_OUT="$WORK/out/leg.tar" APKO_BUILD_ROOT="$WORK/root" \
  bash "$WORK/build-step.sh" > "$WORK/run" 2>&1 || { cat "$WORK/run" >&2; fail "build step failed"; }

grep -q '^CHAINCTL auth login --identity abc/def$' "$WORK/log" || fail "identity login missing"
grep -q "^CHAINCTL auth login --identity abc/def --audience $HOST\$" "$WORK/log" || fail "audience login missing"
grep -q '^DOCKER .*\[-e\] \[HTTP_AUTH\]' "$WORK/log" || fail "docker does not receive HTTP_AUTH by name"
grep -q "HTTP_AUTH=basic:$HOST:user:$TOKEN" "$WORK/log" || fail "docker process does not receive the token"
if grep -q "\[$TOKEN" "$WORK/log"; then fail "token appears in an argument"; fi
if grep -v -F '::add-mask::' "$WORK/run" | grep -q -F "$TOKEN"; then fail "token printed in the step output"; fi
if grep -q -F "$TOKEN" "$WORK/github-output"; then fail "token written to GITHUB_OUTPUT"; fi
grep -q '^CHAINCTL auth logout' "$WORK/log" && fail "build step logged out itself"
[ -f "$WORK/out/leg.tar" ] || fail "archive was not written to tarball"
grep -q '^DOCKER load' "$WORK/log" && fail "assemble step loaded the archive into docker"

echo "assemble-image tests passed"
