#!/usr/bin/env bash
# Builds one amd64 apko image inside the pinned apko sandbox image.
#
# Environment:
#   APKO_SANDBOX, APKO_BIN, APKO_CONFIG, APKO_TAG, APKO_REPOSITORIES,
#   APKO_LOCKFILE, APKO_CACHE_DIR, APKO_DIGESTS_DIR, APKO_BUILD_ROOT: as in
#     actions/build-image.
#   APKO_AUTH_ENABLED: "true" passes HTTP_AUTH from the environment into the
#     apko container, for unlocked configs that fetch from an authenticated
#     registry. The caller sets HTTP_AUTH only for this process.
#   APKO_TARBALL_OUT: when set, the image archive is copied there and nothing is
#     loaded into the Docker daemon.
set -euo pipefail

APKO_REPOSITORIES="${APKO_REPOSITORIES:-}"
APKO_LOCKFILE="${APKO_LOCKFILE:-}"
APKO_CACHE_DIR="${APKO_CACHE_DIR:-}"
APKO_DIGESTS_DIR="${APKO_DIGESTS_DIR:-}"

config_path="${GITHUB_WORKSPACE}/${APKO_CONFIG}"
config_dir="$(cd "$(dirname "$config_path")" && pwd)"
config_file="$(basename "$config_path")"
out_dir="$(mktemp -d "${APKO_BUILD_ROOT}/apko-build.XXXXXX")"

mounts=(-v "${APKO_BIN}:/usr/bin/apko:ro" -v "${config_dir}:${config_dir}:ro" -v "${out_dir}:${out_dir}")
repo_args=()
if [ -n "$APKO_REPOSITORIES" ]; then
  IFS=',' read -ra repos <<< "$APKO_REPOSITORIES"
  for repo in "${repos[@]}"; do
    mounts+=(-v "${repo}:${repo}:ro")
  done
  repo_args=(-r "$APKO_REPOSITORIES")
fi

network=host
mode_args=(--ignore-signatures)
if [ "${APKO_AUTH_ENABLED:-}" = "true" ] && [ -z "$APKO_LOCKFILE" ]; then
  mode_args=()
  if [ -n "$APKO_REPOSITORIES" ]; then
    mode_args=(--ignore-signatures)
  fi
fi
if [ -n "$APKO_LOCKFILE" ]; then
  if [ -z "$APKO_CACHE_DIR" ] || [ ! -d "$APKO_CACHE_DIR" ]; then
    echo "::error::lockfile $APKO_LOCKFILE needs the apk-cache artifact in cache_dir" >&2
    exit 1
  fi
  lock_path="$(cd "$(dirname "${GITHUB_WORKSPACE}/${APKO_LOCKFILE}")" && pwd)/$(basename "$APKO_LOCKFILE")"
  cache_dir="$(cd "$APKO_CACHE_DIR" && pwd)"
  mounts+=(-v "${lock_path}:${lock_path}:ro" -v "${cache_dir}:${cache_dir}")
  mode_args=(--lockfile "$lock_path" --offline --cache-dir "$cache_dir" --require-strong-checksums)
  local_packages="$("${GITHUB_ACTION_PATH}/local-packages.sh" "$lock_path" "$APKO_DIGESTS_DIR" amd64)"
  while IFS= read -r accepted; do
    if [ -n "$accepted" ]; then
      mode_args+=(--local-package "$accepted")
    fi
  done <<< "$local_packages"
  network=none
fi

auth_args=()
if [ "${APKO_AUTH_ENABLED:-}" = "true" ]; then
  auth_args=(-e HTTP_AUTH)
fi

docker run --rm --network "$network" \
  --entrypoint /usr/bin/apko \
  --workdir "$out_dir" \
  "${mounts[@]}" \
  ${auth_args[@]+"${auth_args[@]}"} \
  "$APKO_SANDBOX" \
  build \
  ${mode_args[@]+"${mode_args[@]}"} \
  --arch amd64 \
  "${repo_args[@]+"${repo_args[@]}"}" \
  "${config_dir}/${config_file}" "$APKO_TAG" "${out_dir}/image.tar"

if [ -n "${APKO_TARBALL_OUT:-}" ]; then
  mkdir -p "$(dirname "$APKO_TARBALL_OUT")"
  cp "${out_dir}/image.tar" "$APKO_TARBALL_OUT"
  echo "apko image archive written to $APKO_TARBALL_OUT"
  exit 0
fi

loaded="$(docker load -i "${out_dir}/image.tar" | sed -n 's/^Loaded image: //p' | tail -n 1)"
if [ -z "$loaded" ]; then
  echo "::error::docker load did not report a loaded image for $APKO_TAG" >&2
  exit 1
fi
docker tag "$loaded" "$APKO_TAG"
