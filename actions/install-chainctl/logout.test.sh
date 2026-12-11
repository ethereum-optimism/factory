#!/usr/bin/env bash
# Tests logout.sh with fake chainctl binaries and a temporary cache directory.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LOGOUT="$SCRIPT_DIR/logout.sh"
WORK=$(mktemp -d)
export HOME="$WORK/home"
export XDG_CACHE_HOME="$WORK/cache"
mkdir -p "$HOME" "$WORK/bin"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/bin/chainctl-ok"
printf '#!/usr/bin/env bash\nexit 1\n' > "$WORK/bin/chainctl-fail"
chmod +x "$WORK/bin"/*

# Logout succeeds: the cache is left to chainctl and the step passes.
mkdir -p "$XDG_CACHE_HOME/chainguard/tokens"
bash "$LOGOUT" "$WORK/bin/chainctl-ok" > "$WORK/ok.log" 2>&1 || fail "successful logout failed the step"
[ -d "$XDG_CACHE_HOME/chainguard/tokens" ] || fail "successful logout removed the cache"

# Logout fails and the cache is removed: the step passes with a warning.
bash "$LOGOUT" "$WORK/bin/chainctl-fail" > "$WORK/removed.log" 2>&1 || { cat "$WORK/removed.log" >&2; fail "failed logout with removable cache failed the step"; }
[ ! -e "$XDG_CACHE_HOME/chainguard" ] || fail "cache still present after failed logout"
grep -q 'chainctl auth logout failed' "$WORK/removed.log" || fail "no warning for failed logout"

# Logout fails and nothing is cached: nothing is left behind, so the step passes.
bash "$LOGOUT" "$WORK/bin/chainctl-fail" > "$WORK/empty.log" 2>&1 || fail "failed logout with no cache failed the step"

# Logout fails and the cache cannot be removed: the step fails.
mkdir -p "$XDG_CACHE_HOME/locked/chainguard/tokens"
export XDG_CACHE_HOME="$XDG_CACHE_HOME/locked"
chmod 500 "$XDG_CACHE_HOME/chainguard"
if bash "$LOGOUT" "$WORK/bin/chainctl-fail" > "$WORK/stuck.log" 2>&1; then
  chmod 700 "$XDG_CACHE_HOME/chainguard"
  fail "failed logout with an unremovable cache passed"
fi
chmod 700 "$XDG_CACHE_HOME/chainguard"
grep -q 'could not be removed' "$WORK/stuck.log" || fail "no error for an unremovable cache"

echo "logout tests passed"
