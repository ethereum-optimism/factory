#!/usr/bin/env bash
# Positive and negative cases for lint-untrusted-permissions.py. Each negative
# case plants one violation in a copy of the repository files and expects the
# lint to fail with a matching message. Copies are created with mktemp and left
# in place.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PY="${PYTHON:-python3}"
LINT="$SCRIPT_DIR/lint-untrusted-permissions.py"
WORK="$(mktemp -d)"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

"$PY" "$LINT" --root "$ROOT" > "$WORK/positive.log" 2>&1 || {
  cat "$WORK/positive.log" >&2
  fail "lint rejected the real workflow"
}
echo "positive: $(cat "$WORK/positive.log")"

# new_case <name>: creates $WORK/<name> with copies of actions/ and the workflows.
new_case() {
  local dir="$WORK/$1"
  mkdir -p "$dir/.github/workflows"
  cp -R "$ROOT/actions" "$dir/actions"
  cp "$ROOT/.github/workflows/build-images.yaml" "$dir/.github/workflows/"
  cp "$ROOT/.github/workflows/build-images-selftest.yaml" "$dir/.github/workflows/"
  cp "$ROOT/.github/workflows/plan-images-test.yaml" "$dir/.github/workflows/"
  echo "$dir"
}

# expect_fail <name> <expected message substring>
expect_fail() {
  local name="$1" expected="$2" dir
  dir="$(new_case "$name")"
  "$PY" - "$dir" "$name" <<'PY'
import sys
root, name = sys.argv[1], sys.argv[2]
wf = f"{root}/.github/workflows/build-images.yaml"
text = open(wf, encoding="utf-8").read()

def mutate(old, new):
    global text
    if text.count(old) != 1:
        raise SystemExit(f"mutation anchor not unique for {name}")
    text = text.replace(old, new)

if name == "planted_job":
    text += (
        "  leak:\n"
        "    runs-on: ubuntu-24.04\n"
        "    permissions:\n"
        "      contents: read\n"
        "      id-token: write\n"
        "    steps:\n"
        "      - run: echo hi\n"
    )
elif name == "login_in_composite":
    path = f"{root}/actions/build-image/action.yml"
    with open(path, "a", encoding="utf-8") as handle:
        handle.write(
            "    - name: Login\n"
            "      uses: docker/login-action@650006c6eb7dba73a995cc03b0b2d7f5ca915bee # v4.2.0\n"
        )
elif name == "environment_on_untrusted":
    mutate("  build:\n    name: build (${{ matrix.image }}, ${{ matrix.builder }})\n",
           "  build:\n    name: build (${{ matrix.image }}, ${{ matrix.builder }})\n    environment: release\n")
elif name == "unpinned_uses":
    text = text.replace("actions/checkout@71cf2267d89c5cb81562390fa70a37fa40b1305e # v6",
                        "actions/checkout@v6", 1)
elif name == "latest_in_action":
    path = f"{root}/actions/smoke-test/action.yml"
    with open(path, encoding="utf-8") as handle:
        content = handle.read()
    content = content.replace("name: 'Smoke test'", "name: 'Smoke test (ghcr.io/example/tool:latest)'", 1)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(content)
elif name == "workflow_permissions":
    mutate("name: Build images (Reusable)\n", "name: Build images (Reusable)\n\npermissions:\n  contents: write\n")
elif name == "secrets_in_result":
    mutate("          PLAN_RESULT: ${{ needs.plan.result }}\n",
           "          PLAN_RESULT: ${{ needs.plan.result }}\n          TOKEN: ${{ secrets.TOKEN }}\n")
elif name == "checkout_order":
    head = text.index("      - name: Checkout caller repository")
    caller_end = text.index("\n      - name:", head + 1) + 1
    caller_block = text[head:caller_end]
    text = text[:head] + text[caller_end:]
    verify = text.index("      - name: Verify factory checkout")
    text = text[:verify] + caller_block + text[verify:]
elif name == "smoke_without_caller_checkout":
    start = text.index("  smoke:\n")
    head = text.index("      - name: Checkout caller repository", start)
    end = text.index("\n      - name:", head + 1) + 1
    text = text[:head] + text[end:]
elif name == "selftest_caller_read_only":
    selftest = f"{root}/.github/workflows/build-images-selftest.yaml"
    text_st = open(selftest, encoding="utf-8").read()
    text_st = text_st.replace("      id-token: write\n      attestations: write\n", "", 1)
    open(selftest, "w", encoding="utf-8").write(text_st)
elif name == "privileged_without_trusted_if":
    mutate("    if: ${{ always() && needs.plan.outputs.trusted == 'true' && needs.plan.outputs.has_manifest == 'true' && needs.publish.result == 'success' }}",
           "    if: ${{ always() && needs.plan.outputs.has_manifest == 'true' }}")
elif name == "fetch_runs_repo_script":
    mutate("      - name: Fetch locked APKs\n",
           "      - name: Build helper\n        run: ./scripts/prepare.sh\n\n      - name: Fetch locked APKs\n")
elif name == "fetch_runs_repo_script_interpreter":
    mutate("      - name: Fetch locked APKs\n",
           "      - name: Build helper\n        run: bash scripts/prepare.sh\n\n      - name: Fetch locked APKs\n")
elif name == "fetch_uses_repo_action":
    mutate("      - name: Fetch locked APKs\n",
           "      - name: Repository action\n        uses: ./.github/actions/prepare\n\n      - name: Fetch locked APKs\n")
elif name == "fetch_uses_other_factory_action":
    mutate("      - name: Fetch locked APKs\n",
           "      - name: Plan again\n        uses: ./.factory/actions/plan-images\n        with:\n          trusted: 'false'\n\n      - name: Fetch locked APKs\n")
elif name == "fetch_action_runs_workspace_script":
    path = f"{root}/actions/fetch-apks/action.yml"
    with open(path, encoding="utf-8") as handle:
        content = handle.read()
    old = 'python3 -I "${GITHUB_ACTION_PATH}/fetch_apks.py"'
    if content.count(old) != 1:
        raise SystemExit("fetch-apks anchor not unique")
    content = content.replace(old, 'python3 -I "${GITHUB_WORKSPACE}/fetch_apks.py"')
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(content)
elif name == "fetch_extra_permission":
    mutate("    if: needs.plan.outputs.has_apk_fetch == 'true'\n    runs-on: ubuntu-24.04\n    timeout-minutes: 15\n    permissions:\n      contents: read\n      id-token: write\n",
           "    if: needs.plan.outputs.has_apk_fetch == 'true'\n    runs-on: ubuntu-24.04\n    timeout-minutes: 15\n    permissions:\n      contents: read\n      id-token: write\n      packages: write\n")
elif name == "fetch_environment":
    mutate("  fetch-apks:\n    name: fetch-apks\n", "  fetch-apks:\n    name: fetch-apks\n    environment: release\n")
elif name == "chainctl_outside_fetch":
    mutate("      - name: Set up Go for ko\n        if: matrix.mode == 'ko'\n        uses: actions/setup-go@4a3601121dd01d1626a1e23e37211e3254c1c06c # v6\n        with:\n          go-version-file: ${{ matrix.go_version_file || format('{0}/go.mod', matrix.context) }}\n          cache: false\n\n      - name: Install ko\n        if: matrix.mode == 'ko'\n        uses: ./.factory/actions/install-ko\n\n      - name: Download assembled image\n",
           "      - name: Install chainctl\n        uses: ./.factory/actions/install-chainctl\n\n      - name: Download assembled image\n")
elif name == "assemble_reaches_smoke":
    mutate("      - name: Upload assembled image\n",
           "      - name: Smoke test\n        uses: ./.factory/actions/smoke-test\n        with:\n          image: x\n          arch: amd64\n\n      - name: Upload assembled image\n")
elif name == "publish_without_artifact_metadata":
    start = text.index("  publish:\n")
    line = "      artifact-metadata: write\n"
    index = text.index(line, start)
    text = text[:index] + text[index + len(line):]
elif name == "smoke_with_artifact_metadata":
    start = text.index("  smoke:\n")
    permissions = text.index("    permissions:\n", start)
    token = "      id-token: write\n"
    index = text.index(token, permissions) + len(token)
    text = text[:index] + "      artifact-metadata: write\n" + text[index:]
elif name == "smoke_after_promote":
    head = text.index("      - name: Smoke test staged digest\n")
    end = text.index("\n      - name:", head + 1) + 1
    smoke_block = text[head:end]
    text = text[:head] + text[end:]
    refresh = text.index("      - name: Refresh registry auth for attestation push\n")
    text = text[:refresh] + smoke_block + text[refresh:]
elif name == "smoke_continue_on_error":
    mutate("      - name: Smoke test staged digest\n",
           "      - name: Smoke test staged digest\n        continue-on-error: true\n")
elif name == "smoke_if_changed":
    mutate("      - name: Smoke test staged digest\n        if: matrix.has_smoke && matrix.smoke_arch != ''\n",
           "      - name: Smoke test staged digest\n        if: matrix.has_smoke && matrix.smoke_arch != '' && matrix.kind == 'apko'\n")
elif name == "promote_if_always":
    mutate("      - name: Copy the tested digest to the registry\n",
           "      - name: Copy the tested digest to the registry\n        if: always()\n")
elif name == "promote_continue_on_error":
    mutate("      - name: Copy the tested digest to the registry\n",
           "      - name: Copy the tested digest to the registry\n        continue-on-error: true\n")
elif name == "token_in_build_job":
    mutate("      - name: Download assembled image\n",
           "      - name: Leak\n        run: echo \"$HTTP_AUTH\"\n\n      - name: Download assembled image\n")
elif name == "token_name_in_reached_action":
    action = f"{root}/actions/build-image/action.yml"
    content = open(action, encoding="utf-8").read()
    if content.count("Build one image for amd64") != 1:
        raise SystemExit("anchor not unique for token_name_in_reached_action")
    open(action, "w", encoding="utf-8").write(content.replace("Build one image for amd64", "Build one image for amd64 with APKO_AUTH_ENABLED"))
elif name == "token_script_forbidden_token":
    script = f"{root}/actions/build-image/apko-build.sh"
    content = open(script, encoding="utf-8").read()
    open(script, "w", encoding="utf-8").write(content + "gcloud auth print-access-token\n")
elif name == "source_artifact_outside_packages":
    mutate("          PLAN_RESULT: ${{ needs.plan.result }}\n",
           "          PLAN_RESULT: ${{ needs.plan.result }}\n          SOURCE: ${{ inputs.source_artifact }}\n")
elif name == "token_file_command_script":
    script = f"{root}/actions/build-image/apko-build.sh"
    content = open(script, encoding="utf-8").read()
    open(script, "w", encoding="utf-8").write(content + 'echo "HTTP_AUTH=$HTTP_AUTH" >> "$GITHUB_ENV"\n')
elif name == "print_access_token_output":
    leak = f"{root}/.github/workflows/token-leak.yaml"
    with open(leak, "w", encoding="utf-8") as handle:
        handle.write('echo "token=$(gcloud auth print-access-token)" >> "$GITHUB_OUTPUT"\n')
else:
    raise SystemExit(f"unknown case {name}")
open(wf, "w", encoding="utf-8").write(text)
PY
  set +e
  "$PY" "$LINT" --root "$dir" > "$dir.log" 2>&1
  local rc=$?
  set -e
  if [ "$rc" -eq 0 ]; then
    cat "$dir.log" >&2
    fail "$name: lint passed but should have failed"
  fi
  if ! grep -q -- "$expected" "$dir.log"; then
    cat "$dir.log" >&2
    fail "$name: expected message containing: $expected"
  fi
  echo "negative $name: rejected ($expected)"
}

expect_fail planted_job "job leak"
expect_fail login_in_composite "docker/login-action"
expect_fail environment_on_untrusted "unprivileged job must not declare an environment"
expect_fail unpinned_uses "not pinned to a 40-hex SHA"
expect_fail latest_in_action ":latest"
expect_fail workflow_permissions "workflow-level permissions"
expect_fail secrets_in_result "references secrets"
expect_fail checkout_order "caller checkout must precede"
expect_fail smoke_without_caller_checkout "runs smoke-test without a caller checkout"
expect_fail selftest_caller_read_only "must grant exactly"
expect_fail privileged_without_trusted_if "unprivileged job must not declare an environment"
expect_fail fetch_runs_repo_script "fetch-apks run step may execute repository code"
expect_fail fetch_runs_repo_script_interpreter "fetch-apks run step may execute repository code"
expect_fail fetch_uses_repo_action "fetch-apks uses a repository action"
expect_fail fetch_uses_other_factory_action "fetch-apks may only use the"
expect_fail fetch_action_runs_workspace_script "reached from fetch-apks may execute repository code"
expect_fail fetch_extra_permission "fetch-apks permissions must be exactly"
expect_fail fetch_environment "fetch-apks must not declare an environment"
expect_fail token_in_build_job "job build references HTTP_AUTH"
expect_fail token_name_in_reached_action "reached by job build references APKO_AUTH_ENABLED"
expect_fail token_file_command_script "writes a token variable to a file command"
expect_fail token_script_forbidden_token "invoked by assemble-image references 'gcloud'"
expect_fail chainctl_outside_fetch "only the fetch-apks, assemble or publish job may reach actions/install-chainctl"
expect_fail assemble_reaches_smoke "assemble may only use the"
expect_fail publish_without_artifact_metadata "privileged permissions must be"
expect_fail smoke_with_artifact_metadata "privileged permissions must be"
expect_fail smoke_after_promote "promote-image step is not preceded by a smoke-test step"
expect_fail smoke_continue_on_error "smoke-test step must not set continue-on-error"
expect_fail smoke_if_changed "smoke-test step if must be exactly"
expect_fail promote_if_always "promote-image step if must not contain always()"
expect_fail promote_continue_on_error "promote-image step must not set continue-on-error"
expect_fail source_artifact_outside_packages "only the packages job may reference inputs.source_artifact"
expect_fail print_access_token_output "writes print-access-token output to a file command"

echo "lint self-tests passed"
