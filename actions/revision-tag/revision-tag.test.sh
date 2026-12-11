#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/actions/revision-tag/revision-tag.sh"
WORK="$(mktemp -d)"
STORE="$WORK/store"
mkdir -p "$WORK/bin" "$STORE"

cat > "$WORK/bin/crane" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
dir_of() { printf '%s/%s' "$STORE" "$(printf '%s' "$1" | tr '/:' '__')"; }
cmd="$1"; shift
case "$cmd" in
  ls)
    [ -z "${FAIL_LS:-}" ] || { echo "ls failed" >&2; exit 1; }
    dir="$(dir_of "$1")"
    calls=0
    [ ! -f "$dir.ls-calls" ] || calls="$(cat "$dir.ls-calls")"
    calls=$((calls + 1))
    mkdir -p "$dir"
    printf '%s' "$calls" > "$dir.ls-calls"
    if [ -n "${APPEAR_ON_SECOND_LS:-}" ] && [ "$calls" -ge 2 ]; then
      printf '%s' "${APPEAR_ON_SECOND_LS#*=}" > "$dir/${APPEAR_ON_SECOND_LS%%=*}"
    fi
    ls "$dir"
    ;;
  digest)
    repo="${1%:*}"; tag="${1##*:}"
    cat "$(dir_of "$repo")/$tag" 2>/dev/null || { echo "MANIFEST_UNKNOWN $1" >&2; exit 1; }
    echo
    ;;
  tag)
    repo="${1%@*}"; digest="${1##*@}"
    if [ -n "${CORRUPT_TAG:-}" ]; then
      digest="sha256:$(printf 'f%.0s' $(seq 1 64))"
    fi
    mkdir -p "$(dir_of "$repo")"
    printf '%s' "$digest" > "$(dir_of "$repo")/$2"
    echo "$repo:$2=$digest" >> "$STORE/tag.log"
    ;;
  *) echo "unexpected crane $cmd" >&2; exit 1 ;;
esac
FAKE
chmod +x "$WORK/bin/crane"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

digest_of() { printf 'sha256:%s' "$(printf "$1%.0s" $(seq 1 64))"; }
D1="$(digest_of 1)"
D2="$(digest_of 2)"
D3="$(digest_of 3)"
REGISTRY=registry.example.invalid/images
dir_of() { printf '%s/%s' "$STORE" "$(printf '%s' "$1" | tr '/:' '__')"; }

seed() {
  local repo="$REGISTRY/$1" tag="$2" digest="$3"
  mkdir -p "$(dir_of "$repo")"
  printf '%s' "$digest" > "$(dir_of "$repo")/$tag"
}

tag_digest() {
  cat "$(dir_of "$REGISTRY/$1")/$2" 2>/dev/null || true
}

tag_count() {
  if [ -f "$STORE/tag.log" ]; then wc -l < "$STORE/tag.log" | tr -d ' '; else echo 0; fi
}

entry() {
  jq -c -n --arg id "$1" --arg registry "$REGISTRY" --arg repository "$2" --arg version "$3" --arg suffix "${4:-}" \
    '{id: $id, image: $id, registry: $registry, repository: $repository, version: $version, suffix: $suffix}'
}

published() {
  jq -c -n --arg id "$1" --arg digest "$2" '{id: $id, digest: $digest}'
}

run_tag() {
  local name="$1" matrix="$2" images="$3"
  shift 3
  env PATH="$WORK/bin:$PATH" STORE="$STORE" REVISION_MATRIX="$matrix" IMAGES="$images" "$@" \
    bash "$SCRIPT" > "$WORK/$name.log" 2>&1
}

expect_log() {
  grep -q -F -- "$2" "$WORK/$1.log" || fail "$1: log does not contain '$2': $(cat "$WORK/$1.log")"
}

run_tag empty '[]' '[]' || fail "an empty matrix failed: $(cat "$WORK/empty.log")"
[ "$(tag_count)" = "0" ] || fail "an empty matrix tagged something"

seed app unrelated "$D3"
seed app 1.0.0-20261201-0123456789ab "$D3"
run_tag first "[$(entry app-apko app 1.0.0)]" "[$(published app-apko "$D1")]" || fail "first run failed: $(cat "$WORK/first.log")"
[ "$(tag_digest app 1.0.0-r0)" = "$D1" ] || fail "no tags did not give r0"
expect_log first "revision-tag: image=app-apko version=1.0.0 previous=none@none action=tagged tag=1.0.0-r0"

before="$(tag_count)"
run_tag same "[$(entry app-apko app 1.0.0)]" "[$(published app-apko "$D1")]" || fail "same digest run failed: $(cat "$WORK/same.log")"
[ "$(tag_count)" = "$before" ] || fail "the same digest was tagged again"
[ -z "$(tag_digest app 1.0.0-r1)" ] || fail "the same digest created r1"
expect_log same "previous=1.0.0-r0@${D1} action=unchanged tag=1.0.0-r0"

run_tag changed "[$(entry app-apko app 1.0.0)]" "[$(published app-apko "$D2")]" || fail "new digest run failed: $(cat "$WORK/changed.log")"
[ "$(tag_digest app 1.0.0-r1)" = "$D2" ] || fail "a new digest did not give r1"
[ "$(tag_digest app 1.0.0-r0)" = "$D1" ] || fail "r0 moved when r1 was created"
expect_log changed "previous=1.0.0-r0@${D1} action=tagged tag=1.0.0-r1"

run_tag version "[$(entry app-apko app 1.1.0)]" "[$(published app-apko "$D2")]" || fail "new version run failed: $(cat "$WORK/version.log")"
[ "$(tag_digest app 1.1.0-r0)" = "$D2" ] || fail "a new version did not start at r0"
[ -z "$(tag_digest app 1.0.0-r2)" ] || fail "a new version bumped the old version"

run_tag revert "[$(entry app-apko app 1.0.0)]" "[$(published app-apko "$D1")]" || fail "revert run failed: $(cat "$WORK/revert.log")"
[ "$(tag_digest app 1.0.0-r2)" = "$D1" ] || fail "an older digest did not get a new revision"

run_tag suffix "[$(entry app-apko-dev app 1.0.0 -dev)]" "[$(published app-apko-dev "$D3")]" || fail "suffix run failed: $(cat "$WORK/suffix.log")"
[ "$(tag_digest app 1.0.0-r0-dev)" = "$D3" ] || fail "a suffix did not start at r0"
[ -z "$(tag_digest app 1.0.0-r3)" ] || fail "a suffixed image bumped the plain revision"
run_tag suffix_next "[$(entry app-apko-dev app 1.0.0 -dev)]" "[$(published app-apko-dev "$D2")]" || fail "suffix bump failed: $(cat "$WORK/suffix_next.log")"
[ "$(tag_digest app 1.0.0-r1-dev)" = "$D2" ] || fail "a suffixed image did not bump to r1"
before="$(tag_count)"
run_tag plain_after_suffix "[$(entry app-apko app 1.0.0)]" "[$(published app-apko "$D1")]" || fail "plain run after suffix failed"
[ "$(tag_count)" = "$before" ] || fail "suffixed tags changed the plain revision"

seed geth 1.17.10_p1-r0 "$D1"
seed geth 1x17y10_p1-r5 "$D3"
seed geth 1.17.10_p10-r7 "$D3"
seed geth 1.17.10_p1-r0.1 "$D3"
seed geth v1.17.10_p1-r8 "$D3"
seed geth 1.17.10_p1-r9x "$D3"
seed geth 1.17.10_p1-r03 "$D3"
run_tag escape "[$(entry geth-apko geth 1.17.10_p1)]" "[$(published geth-apko "$D2")]" || fail "escape run failed: $(cat "$WORK/escape.log")"
[ "$(tag_digest geth 1.17.10_p1-r1)" = "$D2" ] || fail "tags of other versions were counted: $(cat "$WORK/escape.log")"

for n in 0 1 2 3 4 5 6 7 8 9; do
  seed sorted "2.0-r$n" "$D3"
done
seed sorted 2.0-r10 "$D1"
before="$(tag_count)"
run_tag sort_same "[$(entry sorted-apko sorted 2.0)]" "[$(published sorted-apko "$D1")]" || fail "numeric sort run failed"
[ "$(tag_count)" = "$before" ] || fail "r9 was taken as the highest revision instead of r10"
run_tag sort_bump "[$(entry sorted-apko sorted 2.0)]" "[$(published sorted-apko "$D2")]" || fail "numeric bump run failed"
[ "$(tag_digest sorted 2.0-r11)" = "$D2" ] || fail "r10 was not followed by r11"

seed race 3.0-r0 "$D1"
before="$(tag_count)"
if run_tag race "[$(entry race-apko race 3.0)]" "[$(published race-apko "$D2")]" APPEAR_ON_SECOND_LS="3.0-r1=$D3"; then
  fail "a tag that appeared before tagging was overwritten"
fi
expect_log race "3.0-r1 already exists and is never moved"
[ "$(tag_digest race 3.0-r1)" = "$D3" ] || fail "an existing revision tag was moved"
[ "$(tag_count)" = "$before" ] || fail "crane tag ran for an existing tag"

seed two-a 1.0-r0 "$D1"
run_tag several "[$(entry two-a-apko two-a 1.0),$(entry two-b-apko two-b 4.5.6)]" \
  "[$(published two-b-apko "$D2"),$(published two-a-apko "$D3"),$(published other-docker "$D1")]" || fail "run with two images failed"
[ "$(tag_digest two-a 1.0-r1)" = "$D3" ] || fail "first of two images was not tagged"
[ "$(tag_digest two-b 4.5.6-r0)" = "$D2" ] || fail "second of two images was not tagged"
[ "$(grep -c '^revision-tag: image=' "$WORK/several.log")" = "2" ] || fail "expected one log line per image"

if run_tag missing "[$(entry gone-apko gone 1.0)]" "[$(published app-apko "$D1")]"; then
  fail "an image without a published digest was accepted"
fi
expect_log missing "no published digest"

if run_tag bad_digest "[$(entry gone-apko gone 1.0)]" "[$(published gone-apko sha256:abc)]"; then
  fail "an invalid digest was accepted"
fi

if run_tag verify "[$(entry verify-apko verify 1.0)]" "[$(published verify-apko "$D1")]" CORRUPT_TAG=1; then
  fail "a tag that resolves to another digest was accepted"
fi
expect_log verify "not the published digest"

before="$(tag_count)"
if run_tag ls_fails "[$(entry app-apko app 9.9.9)]" "[$(published app-apko "$D1")]" FAIL_LS=1; then
  fail "a failed tag listing was accepted"
fi
[ "$(tag_count)" = "$before" ] || fail "a failed tag listing still tagged"

if run_tag digit_suffix "[$(entry app-apko app 1.0.0 0)]" "[$(published app-apko "$D1")]"; then
  fail "a suffix starting with a digit was accepted"
fi

smoke_leg() {
  jq -c -n --arg id "$1" --arg artifact "final-$2" '{id: $id, final_artifact: $artifact}'
}

passed() {
  local dir="$WORK/passed-$1"
  shift
  mkdir -p "$dir"
  while [ "$#" -gt 0 ]; do
    printf '%s\n' "$2" > "$dir/$1.txt"
    shift 2
  done
  printf '%s' "$dir"
}

sibling_matrix="[$(entry ok-apko ok 1.0),$(entry unpublished-apko unpublished 1.0),$(entry untested-apko untested 1.0),$(entry plain-apko plain 1.0)]"
sibling_images="[$(published ok-apko "$D1"),$(published untested-apko "$D2"),$(published plain-apko "$D3")]"
sibling_smoke="[$(smoke_leg ok-apko-amd64 ok-apko),$(smoke_leg ok-apko-arm64 ok-apko),$(smoke_leg untested-apko-amd64 untested-apko),$(smoke_leg untested-apko-arm64 untested-apko),$(smoke_leg unpublished-apko-amd64 unpublished-apko)]"
sibling_passed="$(passed sibling ok-apko-amd64 "$D1" ok-apko-arm64 "$D1" untested-apko-amd64 "$D2")"
if run_tag sibling "$sibling_matrix" "$sibling_images" SMOKE_MATRIX="$sibling_smoke" SMOKE_PASSED_DIR="$sibling_passed"; then
  fail "a run with untagged images succeeded"
fi
[ "$(tag_digest ok 1.0-r0)" = "$D1" ] || fail "an image that passed was not tagged next to a failed sibling: $(cat "$WORK/sibling.log")"
[ "$(tag_digest plain 1.0-r0)" = "$D3" ] || fail "an image without smoke tests was not tagged next to a failed sibling"
[ -z "$(tag_digest unpublished 1.0-r0)" ] || fail "an image without a published digest was tagged"
[ -z "$(tag_digest untested 1.0-r0)" ] || fail "an image with a failed smoke leg was tagged"
expect_log sibling "revision-tag: image=ok-apko version=1.0 previous=none@none action=tagged tag=1.0-r0"
expect_log sibling "revision-tag: image=unpublished-apko action=skipped reason=no published digest for this run"
expect_log sibling "revision-tag: image=untested-apko action=skipped reason=smoke test untested-apko-arm64 did not pass"
expect_log sibling "2 of 4 images were not tagged"
[ "$(grep -c '^revision-tag: image=' "$WORK/sibling.log")" = "4" ] || fail "expected one log line per image with a failed sibling"

run_tag sibling_healed "$sibling_matrix" "[$(published ok-apko "$D1"),$(published untested-apko "$D2"),$(published plain-apko "$D3"),$(published unpublished-apko "$D2")]" \
  SMOKE_MATRIX="$sibling_smoke" \
  SMOKE_PASSED_DIR="$(passed healed ok-apko-amd64 "$D1" ok-apko-arm64 "$D1" untested-apko-amd64 "$D2" untested-apko-arm64 "$D2" unpublished-apko-amd64 "$D2")" \
  || fail "the next complete run failed: $(cat "$WORK/sibling_healed.log")"
[ "$(tag_digest untested 1.0-r0)" = "$D2" ] || fail "the next complete run did not tag the image skipped before"
[ "$(tag_digest unpublished 1.0-r0)" = "$D2" ] || fail "the next complete run did not tag the image unpublished before"
expect_log sibling_healed "image=ok-apko version=1.0 previous=1.0-r0@${D1} action=unchanged tag=1.0-r0"

if run_tag smoke_other_digest "[$(entry stale-apko stale 1.0)]" "[$(published stale-apko "$D2")]" \
    SMOKE_MATRIX="[$(smoke_leg stale-apko-amd64 stale-apko)]" SMOKE_PASSED_DIR="$(passed stale stale-apko-amd64 "$D1")"; then
  fail "a smoke result for another digest was accepted"
fi
expect_log smoke_other_digest "not for the published digest"
[ -z "$(tag_digest stale 1.0-r0)" ] || fail "an image smoke tested at another digest was tagged"

if run_tag smoke_no_dir "[$(entry nodir-apko nodir 1.0)]" "[$(published nodir-apko "$D1")]" \
    SMOKE_MATRIX="[$(smoke_leg nodir-apko-amd64 nodir-apko)]"; then
  fail "a planned smoke leg without any result was accepted"
fi
[ -z "$(tag_digest nodir 1.0-r0)" ] || fail "an image without smoke results was tagged"

seed writer 5.0-r0 "$D1"
before="$(tag_count)"
if run_tag writers "[$(entry writer-apko writer 5.0),$(entry bystander-apko bystander 5.0)]" \
    "[$(published writer-apko "$D2"),$(published bystander-apko "$D2")]" APPEAR_ON_SECOND_LS="5.0-r1=$D3"; then
  fail "a run that lost a tag to another writer succeeded"
fi
expect_log writers "writer:5.0-r1 already exists and is never moved"
[ "$(tag_digest writer 5.0-r1)" = "$D3" ] || fail "the tag of another writer was moved"
[ "$(tag_digest bystander 5.0-r0)" = "$D2" ] || fail "an image was not tagged after another image lost its tag to a second writer"
[ "$(tag_count)" = "$((before + 1))" ] || fail "expected exactly one tag write next to a refused one"

[ "$(tag_digest app 1.0.0-r0)" = "$D1" ] || fail "r0 changed during the tests"
[ "$(tag_digest app 1.0.0-r1)" = "$D2" ] || fail "r1 changed during the tests"
if [ "$(cut -d= -f1 "$STORE/tag.log" | sort | uniq -d | wc -l | tr -d ' ')" != "0" ]; then
  fail "a tag was written twice: $(cut -d= -f1 "$STORE/tag.log" | sort | uniq -d)"
fi

# Entries with version_from_sbom take their version from the publish-time artifact.
sbom_entry() {
  jq -c -n --arg id "$1" --arg registry "$REGISTRY" --arg repository "$2" --arg suffix "${3:-}" \
    '{id: $id, image: $id, registry: $registry, repository: $repository, version: "", suffix: $suffix, version_from_sbom: true}'
}
VERSIONS="$WORK/versions"
mkdir -p "$VERSIONS"
printf '2.0.0\n' > "$VERSIONS/sbom-apko.txt"
run_tag sbom_ok "[$(sbom_entry sbom-apko sbomapp)]" "[$(published sbom-apko "$D1")]" REVISION_VERSIONS_DIR="$VERSIONS" \
  || fail "sbom run failed: $(cat "$WORK/sbom_ok.log")"
expect_log sbom_ok "revision-tag: image=sbom-apko version=2.0.0 previous=none@none action=tagged tag=2.0.0-r0"
[ "$(tag_digest sbomapp 2.0.0-r0)" = "$D1" ] || fail "sbom entry was not tagged with its digest"

run_tag sbom_missing "[$(sbom_entry sbom-missing-apko sbomapp)]" "[$(published sbom-missing-apko "$D2")]" REVISION_VERSIONS_DIR="$VERSIONS" \
  && fail "an unlocked entry without a version artifact was tagged"
expect_log sbom_missing "no version was read from the SBOM at publish"
[ -z "$(tag_digest sbomapp 2.0.0-r1)" ] || fail "a tag was written without a version artifact"

printf '3.0.0\n' > "$VERSIONS/sbom-two-a-apko.txt"
printf '3.0.0\n' > "$VERSIONS/sbom-two-b-apko.txt"
run_tag sbom_collide "[$(sbom_entry sbom-two-a-apko collide), $(sbom_entry sbom-two-b-apko collide)]" \
  "[$(published sbom-two-a-apko "$D1"), $(published sbom-two-b-apko "$D2")]" REVISION_VERSIONS_DIR="$VERSIONS" \
  && fail "two unlocked entries with the same version and suffix were both accepted"
expect_log sbom_collide "sbom-two-a-apko: shares repository"
expect_log sbom_collide "would collide"
[ -z "$(tag_digest collide 3.0.0-r0)" ] || fail "a colliding entry was tagged"

printf '4.0.0\n' > "$VERSIONS/sbom-mixed-apko.txt"
run_tag sbom_mixed_collide "[$(entry mixed-apko mixed 4.0.0), $(sbom_entry sbom-mixed-apko mixed)]" \
  "[$(published mixed-apko "$D1"), $(published sbom-mixed-apko "$D2")]" REVISION_VERSIONS_DIR="$VERSIONS" \
  && fail "a locked and an unlocked entry that collide were both accepted"
expect_log sbom_mixed_collide "would collide"
[ -z "$(tag_digest mixed 4.0.0-r0)" ] || fail "a colliding locked entry was tagged"

printf 'bad~version\n' > "$VERSIONS/sbom-bad-apko.txt"
run_tag sbom_bad "[$(sbom_entry sbom-bad-apko badapp)]" "[$(published sbom-bad-apko "$D1")]" REVISION_VERSIONS_DIR="$VERSIONS" \
  && fail "an invalid SBOM version was accepted"
expect_log sbom_bad "does not give a valid tag"

echo "revision-tag tests passed"
