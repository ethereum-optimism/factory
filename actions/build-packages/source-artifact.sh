#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  check-name)
    name="${2:-}"
    case "$name" in
      ""|apk-cache|apks-*|apk-digests-*|assembled-*|final-*|pushed-*|smoke-passed-*|revision-version-*)
        echo "source artifact name is empty or reserved: '$name'" >&2
        exit 1
        ;;
    esac
    ;;
  verify)
    dir="${2:?directory required}"
    expected="${3:?expected sha256 required}"
    if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
      echo "source artifact sha256 is not 64 lowercase hex characters" >&2
      exit 1
    fi
    shopt -s nullglob dotglob
    files=("$dir"/*)
    if [ "${#files[@]}" -ne 1 ] || [ ! -f "${files[0]}" ]; then
      echo "source artifact must contain exactly one file in $dir, found ${#files[@]} entries" >&2
      exit 1
    fi
    actual="$(sha256sum "${files[0]}" | cut -d' ' -f1)"
    echo "source artifact ${files[0]##*/} sha256:$actual"
    if [ "$actual" != "$expected" ]; then
      echo "source artifact sha256 mismatch: expected $expected" >&2
      exit 1
    fi
    ;;
  *)
    echo "usage: source-artifact.sh check-name NAME | verify DIR SHA256" >&2
    exit 2
    ;;
esac
