#!/usr/bin/env bash
# Runs the "Publish with apko" step of action.yml with stub chainctl, docker and
# apko. The stub docker runs the container payload on the host, with
# /usr/bin/apko replaced by a stub that logs its arguments, so the test checks
# which process receives the Chainguard token and which signature flags apko gets.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ACTION_DIR="$ROOT/actions/publish-image"
WORK="$(mktemp -d)"
TOKEN=TOKEN-fixture-123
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
previous=''
for arg in "$@"; do
  if [ "$previous" = -e ] && [[ "$arg" == *=* ]]; then
    export "$arg"
  fi
  previous="$arg"
done
if [ "$#" -ge 2 ] && [ "${*: -2:1}" = "-c" ]; then
  payload="${*: -1}"
  bash -c "${payload//\/usr\/bin\/apko/$STUB_DIR/apko}"
fi
STUB

cat > "$WORK/stub/apko" <<'STUB'
#!/usr/bin/env bash
{
  printf 'APKO'
  for arg in "$@"; do printf ' [%s]' "$arg"; done
  printf '\n'
} >> "$STUB_LOG"
mkdir -p "$APKO_OUT_DIR/sbom"
printf '[{"arch":"amd64","subject_digest":"sha256:%s","sbom_manifest_digest":"sha256:%s"}]\n' \
  "$(printf 'a%.0s' {1..64})" "$(printf 'b%.0s' {1..64})" > "$APKO_OUT_DIR/sbom/sbom-referrers.json"
printf 'registry.invalid/x:tag@sha256:%s\n' "$(printf 'c%.0s' {1..64})"
STUB
chmod +x "$WORK/stub"/*

# The step body, exactly as the action runs it.
yq -r '.runs.steps[] | select(.id == "apko") | .run' "$ACTION_DIR/action.yml" > "$WORK/apko-step.sh"
[ -s "$WORK/apko-step.sh" ] || fail "apko step not found"

# run_publish <name> <apk_auth request> <repositories> <lockfile>
run_publish() {
  local name="$1" request="$2" repos="$3" lockfile="$4"
  : > "$WORK/$name.log"
  : > "$WORK/$name.out"
  env -i PATH="$WORK/stub:/usr/bin:/bin:$(dirname "$(command -v yq)"):$(dirname "$(command -v jq)")" \
    STUB_LOG="$WORK/$name.log" STUB_DIR="$WORK/stub" TOKEN_FIXTURE="$TOKEN" CHAINCTL="$WORK/stub/chainctl" \
    GITHUB_ACTION_PATH="$ACTION_DIR" GITHUB_WORKSPACE="$WORK/ws" GITHUB_OUTPUT="$WORK/$name.out" \
    ACTIONS_ID_TOKEN_REQUEST_URL=https://oidc.invalid/token \
    APKO_SANDBOX=sb:img APKO_BIN=/bin/true APKO_CONFIG=apko/a.yaml APKO_TAG="registry.invalid/x:tag" \
    APKO_REPOSITORIES="$repos" APKO_ARCHS=amd64 APKO_LOCKFILE="$lockfile" APKO_CACHE_DIR= \
    APKO_DIGESTS_DIR= APKO_BUILD_ROOT="$WORK/root" APKO_REPRODUCIBLE=false APK_AUTH_REQUEST="$request" \
    bash "$WORK/apko-step.sh" > "$WORK/$name.run" 2>&1 || { cat "$WORK/$name.run" >&2; fail "$name: step failed"; }
}

AUTH="{\"host\":\"$HOST\",\"path_prefix\":\"/org/\",\"redirect_hosts\":[],\"identity\":\"abc/def\"}"

# Without authentication: no chainctl, no token in docker, apko ignores signatures as before.
run_publish plain "" "" ""
if grep -q '^CHAINCTL' "$WORK/plain.log"; then fail "unauthenticated publish called chainctl"; fi
grep -q -F '[-e] [HTTP_AUTH]' "$WORK/plain.log" && fail "unauthenticated publish passes HTTP_AUTH"
grep -q '^APKO .*\[--ignore-signatures\]' "$WORK/plain.log" || fail "unauthenticated publish lost --ignore-signatures"

# Authenticated, no same-run packages: the token reaches docker by name only,
# apko keeps signature verification.
run_publish auth_plain "$AUTH" "" ""
grep -q '^CHAINCTL auth login --identity abc/def$' "$WORK/auth_plain.log" || fail "identity login missing"
grep -q "^CHAINCTL auth login --identity abc/def --audience $HOST\$" "$WORK/auth_plain.log" || fail "audience login missing"
grep -q '^DOCKER .*\[-e\] \[HTTP_AUTH\] \[-e\] \[APKO_AUTH_ENABLED\]' "$WORK/auth_plain.log" || fail "docker does not get HTTP_AUTH by name"
grep -q "HTTP_AUTH=basic:$HOST:user:$TOKEN" "$WORK/auth_plain.log" || fail "docker process does not receive the token"
if grep -F "[$TOKEN" "$WORK/auth_plain.log" >/dev/null; then fail "token appears in an argument"; fi
grep -q '^APKO .*\[--ignore-signatures\]' "$WORK/auth_plain.log" && fail "authenticated publish without packages ignores signatures"
if grep -q -F "$TOKEN" "$WORK/auth_plain.out"; then fail "token written to GITHUB_OUTPUT"; fi
if grep -v -F '::add-mask::' "$WORK/auth_plain.run" | grep -q -F "$TOKEN"; then fail "token printed in the step output"; fi
grep -q '^CHAINCTL auth logout' "$WORK/auth_plain.log" && fail "publish step logged out; the action does that in a later step"

# Authenticated with same-run packages: signatures are not verified against the stub-free index, so apko gets the override.
run_publish auth_repo "$AUTH" "/r/one" ""
grep -q '^APKO .*\[--ignore-signatures\]' "$WORK/auth_repo.log" || fail "authenticated publish with packages does not ignore signatures"

echo "apko publish auth tests passed"
