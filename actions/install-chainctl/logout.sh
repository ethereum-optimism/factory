#!/usr/bin/env bash
# Logs chainctl out. When logout fails, removes the token cache that chainctl
# keeps for the job, and fails only if that cache is still present afterwards.
#
# Usage: logout.sh <path to chainctl>
set -uo pipefail

chainctl_bin="${1:?chainctl path required}"
if "$chainctl_bin" auth logout; then
  exit 0
fi

echo "::warning::chainctl auth logout failed; removing the chainctl token cache" >&2
cache_dirs=("${XDG_CACHE_HOME:-$HOME/.cache}/chainguard" "$HOME/Library/Caches/chainguard")
for dir in "${cache_dirs[@]}"; do
  rm -rf -- "$dir" || true
done
for dir in "${cache_dirs[@]}"; do
  if [ -e "$dir" ]; then
    echo "::error::chainctl logout failed and ${dir} could not be removed" >&2
    exit 1
  fi
done
exit 0
