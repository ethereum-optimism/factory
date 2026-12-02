#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PROMOTE="$ROOT/actions/promote-image/promote.sh"
WORK="$(mktemp -d)"
STORE="$WORK/store"
mkdir -p "$WORK/bin" "$STORE"

if ! command -v sha256sum > /dev/null; then
  cat > "$WORK/bin/sha256sum" <<'SHIM'
#!/usr/bin/env bash
exec shasum -a 256 "$@"
SHIM
  chmod +x "$WORK/bin/sha256sum"
fi

cat > "$WORK/bin/crane" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
key() { printf '%s' "$1" | tr '/:@' '___'; }
repo_of() { local r="${1%@*}"; if [[ "${r##*/}" == *:* ]]; then r="${r%:*}"; fi; printf '%s' "$r"; }
cmd="$1"; shift
case "$cmd" in
  manifest)
    cat "$STORE/$(key "$1")"
    ;;
  copy)
    [ -f "$STORE/$(key "$1")" ] || { echo "no such ref $1" >&2; exit 1; }
    if [ -n "${CORRUPT_COPY:-}" ]; then
      printf 'corrupted' > "$STORE/$(key "$2")"
    else
      cp "$STORE/$(key "$1")" "$STORE/$(key "$2")"
    fi
    digest="sha256:$(sha256sum < "$STORE/$(key "$2")" | awk '{print $1}')"
    alias="$STORE/$(key "$(repo_of "$2")@$digest")"
    [ "$alias" = "$STORE/$(key "$2")" ] || cp "$STORE/$(key "$2")" "$alias"
    echo "$2" >> "$STORE/log"
    ;;
  tag)
    src="$1"; tag="$2"
    cp "$STORE/$(key "$src")" "$STORE/$(key "$(repo_of "$src"):$tag")"
    echo "$(repo_of "$src"):$tag" >> "$STORE/log"
    ;;
  digest)
    printf 'sha256:%s\n' "$(sha256sum < "$STORE/$(key "$1")" | awk '{print $1}')"
    ;;
  ls)
    cat "$STORE/ls-$(key "$1")" 2>/dev/null || true
    ;;
  auth)
    [ "$1" = token ] && [ -n "${REGISTRY_TOKEN:-}" ] || exit 1
    printf '{"token":"%s"}\n' "$REGISTRY_TOKEN"
    ;;
  *) echo "unexpected crane $cmd" >&2; exit 1 ;;
esac
FAKE
chmod +x "$WORK/bin/crane"

cat > "$WORK/bin/curl" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
url="${*: -1}"
repo="${url#*://}"
repo="${repo%%/referrers/*}"
repo="${repo/\/v2\//\/}"
if [ -n "${REGISTRY_TOKEN:-}" ] && [[ "$repo" != localhost:* ]]; then
  [[ " $* " == *" Authorization: Bearer ${REGISTRY_TOKEN} "* ]] || exit 22
fi
file="$STORE/api-$(printf '%s' "${repo}@${url##*/referrers/}" | tr '/:@' '___')"
[ -f "$file" ] || exit 22
cat "$file"
FAKE
chmod +x "$WORK/bin/curl"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

key() { printf '%s' "$1" | tr '/:@' '___'; }
SRC=localhost:5000/group/app
DEST=registry.example.invalid/images/group/app
digest_of() { printf 'sha256:%s' "$(PATH="$WORK/bin:$PATH" sha256sum < "$1" | awk '{print $1}')"; }
referrer_index() {
  jq -c -n --arg digest "$1" --arg type "$2" \
    '{schemaVersion: 2, mediaType: "application/vnd.oci.image.index.v1+json", manifests: [{mediaType: "application/vnd.oci.image.manifest.v1+json", digest: $digest, size: 1, artifactType: $type}]}'
}
printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","layers":[]}' > "$WORK/platform.json"
PLATFORM="$(digest_of "$WORK/platform.json")"
cp "$WORK/platform.json" "$STORE/$(key "$SRC@$PLATFORM")"
jq -c -n --arg digest "$PLATFORM" \
  '{schemaVersion: 2, mediaType: "application/vnd.oci.image.index.v1+json", manifests: [{mediaType: "application/vnd.oci.image.manifest.v1+json", digest: $digest, size: 1, platform: {architecture: "amd64", os: "linux"}}]}' > "$WORK/index.json"
DIGEST="$(digest_of "$WORK/index.json")"
cp "$WORK/index.json" "$STORE/$(key "$SRC@$DIGEST")"
jq -c -n --arg digest "$PLATFORM" \
  '{schemaVersion: 2, mediaType: "application/vnd.oci.image.manifest.v1+json", artifactType: "application/spdx+json", subject: {mediaType: "application/vnd.oci.image.manifest.v1+json", digest: $digest, size: 1}, layers: [{mediaType: "application/spdx+json", digest: "sha256:0000000000000000000000000000000000000000000000000000000000000000", size: 1}]}' > "$WORK/sbom.json"
SBOM="$(digest_of "$WORK/sbom.json")"
cp "$WORK/sbom.json" "$STORE/$(key "$SRC@$SBOM")"
FALLBACK="sha256-${PLATFORM#sha256:}"
referrer_index "$SBOM" application/spdx+json > "$STORE/$(key "$SRC:$FALLBACK")"
ATTACH="sha256-${DIGEST#sha256:}.sbom"
cp "$WORK/index.json" "$STORE/$(key "$SRC:$ATTACH")"
printf '%s\n%s\nlatest-local\n' "$ATTACH" "$FALLBACK" > "$STORE/ls-$(key "$SRC")"

promote() {
  local name="$1"
  shift
  env PATH="$WORK/bin:$PATH" STORE="$STORE" SOURCE="$SRC" DEST="$DEST" LEG_ID="$name" \
    RUNNER_TEMP_DIR="$WORK" GITHUB_OUTPUT="$WORK/$name.out" "$@" \
    bash "$PROMOTE" > "$WORK/$name.log" 2>&1
}

promote tagged KIND=apko DIGEST="$DIGEST" SHA_TAG=v1-20261127-0123456789ab REF_TAG=v1 ALIAS_TAGS=latest \
  || fail "tagged promote failed: $(cat "$WORK/tagged.log")"
for tag in v1-20261127-0123456789ab v1 latest "$ATTACH"; do
  grep -q -x -F "$DEST:$tag" "$STORE/log" || fail "tag $tag was not published"
done
grep -q -x -F "digest=$DIGEST" "$WORK/tagged.out" || fail "promote did not output the digest"
[ "$(cat "$WORK/tagged.txt")" = "$DIGEST" ] || fail "promote did not write the digest file"
grep -q -x -F "$DEST:latest-local" "$STORE/log" && fail "promote copied a tag that is not an attachment"
grep -q -x -F "$DEST:$FALLBACK" "$STORE/log" && fail "promote copied the bare referrers fallback tag"
grep -q -x -F "$DEST@$SBOM" "$STORE/log" || fail "SBOM referrer of the platform manifest was not copied by digest"
grep -q -F "copied referrer $SBOM of $PLATFORM" "$WORK/tagged.log" || fail "promote did not report the copied referrer"

: > "$STORE/log"
promote by_digest KIND=docker-arch DIGEST="$DIGEST" || fail "docker-arch promote failed: $(cat "$WORK/by_digest.log")"
grep -q -x -F "$DEST@$DIGEST" "$STORE/log" || fail "docker-arch leg was not copied by digest"
grep -q -x -F "$DEST@$SBOM" "$STORE/log" || fail "docker-arch leg referrer was not copied by digest"

mv "$STORE/$(key "$SRC:$FALLBACK")" "$STORE/api-$(key "$SRC@$PLATFORM")"
printf '%s\n' "$ATTACH" > "$STORE/ls-$(key "$SRC")"
: > "$STORE/log"
promote api KIND=apko DIGEST="$DIGEST" SHA_TAG=abc REF_TAG=main || fail "promote with the referrers API failed: $(cat "$WORK/api.log")"
grep -q -x -F "$DEST@$SBOM" "$STORE/log" || fail "referrer listed by the referrers API was not copied"

jq -c '.subject.digest = "sha256:1111111111111111111111111111111111111111111111111111111111111111"' "$WORK/sbom.json" > "$WORK/stray.json"
STRAY="$(digest_of "$WORK/stray.json")"
cp "$WORK/stray.json" "$STORE/$(key "$SRC@$STRAY")"
referrer_index "$STRAY" application/spdx+json > "$STORE/api-$(key "$SRC@$PLATFORM")"
if promote wrong_subject KIND=apko DIGEST="$DIGEST" SHA_TAG=abc REF_TAG=main; then
  fail "promote accepted a referrer with another subject"
fi
grep -q 'does not refer to' "$WORK/wrong_subject.log" || fail "missing referrer subject error"

rm "$STORE/api-$(key "$SRC@$PLATFORM")"
if promote no_sbom KIND=apko DIGEST="$DIGEST" SHA_TAG=abc REF_TAG=main; then
  fail "promote accepted an apko platform manifest without an SBOM referrer"
fi
grep -q 'has no application/spdx+json referrer' "$WORK/no_sbom.log" || fail "missing SBOM referrer error"
promote no_sbom_ko KIND=ko DIGEST="$DIGEST" SHA_TAG=abc REF_TAG=main || fail "ko promote needs no referrer: $(cat "$WORK/no_sbom_ko.log")"
referrer_index "$SBOM" application/spdx+json > "$STORE/$(key "$SRC:$FALLBACK")"
printf '%s\n%s\n' "$ATTACH" "$FALLBACK" > "$STORE/ls-$(key "$SRC")"

jq -c '.layers[0].digest = "sha256:2222222222222222222222222222222222222222222222222222222222222222"' "$WORK/sbom.json" > "$WORK/published-sbom.json"
PUBLISHED_SBOM="$(digest_of "$WORK/published-sbom.json")"
cp "$WORK/published-sbom.json" "$STORE/$(key "$DEST@$PUBLISHED_SBOM")"
jq -c 'del(.layers) | .artifactType = "application/vnd.dev.sigstore.bundle.v0.3+json"' "$WORK/sbom.json" > "$WORK/bundle.json"
BUNDLE="$(digest_of "$WORK/bundle.json")"
cp "$WORK/bundle.json" "$STORE/$(key "$SRC@$BUNDLE")"
jq -c -s '.[0].manifests += .[1].manifests | .[0]' \
  <(referrer_index "$SBOM" application/spdx+json) \
  <(referrer_index "$BUNDLE" application/vnd.dev.sigstore.bundle.v0.3+json) > "$STORE/$(key "$SRC:$FALLBACK")"

referrer_index "$PUBLISHED_SBOM" application/spdx+json > "$STORE/api-$(key "$DEST@$PLATFORM")"
: > "$STORE/log"
promote republish KIND=apko DIGEST="$DIGEST" SHA_TAG=abc REF_TAG=main || fail "promote onto a published SBOM referrer failed: $(cat "$WORK/republish.log")"
grep -q -x -F "$DEST@$SBOM" "$STORE/log" && fail "SBOM referrer was copied although the destination already has one"
grep -q -F "skipped referrer $SBOM of $PLATFORM: $DEST already has SBOM referrer $PUBLISHED_SBOM" "$WORK/republish.log" \
  || fail "promote did not report the skipped SBOM referrer"
grep -q -x -F "$DEST@$BUNDLE" "$STORE/log" || fail "referrer that is not an SBOM was not copied next to a published SBOM"
grep -q -x -F "digest=$DIGEST" "$WORK/republish.out" || fail "promote onto a published SBOM referrer did not output the digest"

: > "$STORE/log"
promote republish_auth KIND=apko DIGEST="$DIGEST" SHA_TAG=abc REF_TAG=main REGISTRY_TOKEN=secret \
  || fail "promote with an authenticated referrers API failed: $(cat "$WORK/republish_auth.log")"
grep -q -x -F "$DEST@$SBOM" "$STORE/log" && fail "SBOM referrer was copied although the authenticated listing has one"

: > "$STORE/log"
promote republish_docker KIND=docker-arch DIGEST="$DIGEST" || fail "docker-arch promote onto a published SBOM referrer failed: $(cat "$WORK/republish_docker.log")"
grep -q -x -F "$DEST@$SBOM" "$STORE/log" && fail "docker-arch SBOM referrer was copied although the destination already has one"

cp "$STORE/$(key "$SRC:$FALLBACK")" "$WORK/fallback.json"
referrer_index "$STRAY" application/spdx+json > "$STORE/$(key "$SRC:$FALLBACK")"
if promote republish_wrong_subject KIND=apko DIGEST="$DIGEST" SHA_TAG=abc REF_TAG=main; then
  fail "promote skipped a staged SBOM referrer with another subject"
fi
grep -q -F "$SRC@$STRAY does not refer to $PLATFORM" "$WORK/republish_wrong_subject.log" || fail "missing staged referrer subject error"

referrer_index "$BUNDLE" application/vnd.dev.sigstore.bundle.v0.3+json > "$STORE/$(key "$SRC:$FALLBACK")"
if promote republish_no_sbom KIND=apko DIGEST="$DIGEST" SHA_TAG=abc REF_TAG=main; then
  fail "promote accepted an apko platform manifest without a staged SBOM referrer because the destination has one"
fi
grep -q 'has no application/spdx+json referrer' "$WORK/republish_no_sbom.log" || fail "missing SBOM referrer error on a published SBOM"
cp "$WORK/fallback.json" "$STORE/$(key "$SRC:$FALLBACK")"

referrer_index "$BUNDLE" application/vnd.dev.sigstore.bundle.v0.3+json > "$STORE/api-$(key "$DEST@$PLATFORM")"
: > "$STORE/log"
promote other_type KIND=apko DIGEST="$DIGEST" SHA_TAG=abc REF_TAG=main || fail "promote onto a referrer of another type failed: $(cat "$WORK/other_type.log")"
grep -q -x -F "$DEST@$SBOM" "$STORE/log" || fail "SBOM referrer was not copied to a destination that only has other referrers"

cp "$WORK/stray.json" "$STORE/$(key "$DEST@$STRAY")"
referrer_index "$STRAY" application/spdx+json > "$STORE/api-$(key "$DEST@$PLATFORM")"
: > "$STORE/log"
promote other_subject KIND=apko DIGEST="$DIGEST" SHA_TAG=abc REF_TAG=main || fail "promote onto an SBOM of another subject failed: $(cat "$WORK/other_subject.log")"
grep -q -x -F "$DEST@$SBOM" "$STORE/log" || fail "SBOM referrer was not copied although the listed one names another subject"

jq -c -n '{schemaVersion: 2, mediaType: "application/vnd.oci.image.index.v1+json", manifests: []}' > "$STORE/api-$(key "$DEST@$PLATFORM")"
: > "$STORE/log"
promote empty_dest KIND=apko DIGEST="$DIGEST" SHA_TAG=abc REF_TAG=main || fail "promote to a destination without referrers failed: $(cat "$WORK/empty_dest.log")"
grep -q -x -F "$DEST@$SBOM" "$STORE/log" || fail "SBOM referrer was not copied to a destination without one"
grep -q -F "copied referrer $SBOM of $PLATFORM" "$WORK/empty_dest.log" || fail "promote did not report the copied SBOM referrer"
rm "$STORE/api-$(key "$DEST@$PLATFORM")"
referrer_index "$SBOM" application/spdx+json > "$STORE/$(key "$SRC:$FALLBACK")"

if promote corrupt KIND=apko DIGEST="$DIGEST" SHA_TAG=abc REF_TAG=main CORRUPT_COPY=1; then
  fail "promote accepted a published manifest that differs from the tested digest"
fi
grep -q 'not the smoke-tested digest' "$WORK/corrupt.log" || fail "missing digest mismatch error"

if promote bad_digest KIND=apko DIGEST=sha256:abc SHA_TAG=abc REF_TAG=main; then
  fail "promote accepted an invalid digest"
fi

other="sha256:$(printf 'other' | PATH="$WORK/bin:$PATH" sha256sum | awk '{print $1}')"
cp "$WORK/index.json" "$STORE/$(key "$SRC@$other")"
if promote staged_mismatch KIND=apko DIGEST="$other" SHA_TAG=abc REF_TAG=main; then
  fail "promote accepted a staged manifest that does not hash to its digest"
fi
grep -q 'staged manifest' "$WORK/staged_mismatch.log" || fail "missing staged mismatch error"

echo "promote-image tests passed"
