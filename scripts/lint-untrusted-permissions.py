#!/usr/bin/env python3
"""Lint build-images.yaml and the composite actions it reaches.

Every job in the build-images workflow must be one of:

- privileged: environment is exactly "release" and the if condition requires
  needs.plan.outputs.trusted == 'true';
- unprivileged: permissions is exactly {contents: read} (or {} for the result
  job), it has no environment, and neither the job nor any composite action it
  reaches mentions a credential or login primitive;
- the fetch-apks and assemble jobs: permissions is exactly {contents: read,
  id-token: write}, they have no environment, they use only their own factory
  actions plus checkout, upload-artifact, download-artifact and harden-runner,
  and no run script in the job or those actions executes code from the caller
  repository.

Only the fetch-apks job may reach fetch-apks, and only the fetch-apks, assemble
and publish jobs may reach install-chainctl or assemble-image (see
JOB_FACTORY_ALLOWED).

Every job that reaches the smoke-test action must check out the caller
repository.

Only the packages job may reference inputs.source_artifact or
inputs.source_artifact_sha256.

Every job with a promote-image step must run a smoke-test step before it. The
smoke-test step keeps its exact if condition, neither step sets
continue-on-error, and the promote-image step's if condition contains no
status function that would let it run after a failed step.

Across the checked workflows, every uses: must be pinned to a 40-character
commit SHA unless it is a local ./ path, and no ":latest" image reference may
appear in the checked workflows or the actions they reach.

No line under .github/workflows/ or actions/ may contain print-access-token
together with GITHUB_OUTPUT or GITHUB_ENV.
"""

import argparse
import json
import os
import re
import sys

import yaml

FORBIDDEN_IN_UNPRIVILEGED = [
    "google-github-actions/",
    "docker/login-action",
    "chainctl",
    "id-token",
    "ACTIONS_ID_TOKEN",
    "gcloud",
    "secrets.",
]
FORBIDDEN_IN_FETCH = [
    "google-github-actions/",
    "docker/login-action",
    "gcloud",
    "secrets.",
]
FETCH_JOB = "fetch-apks"
ASSEMBLE_JOB = "assemble"
RESTRICTED_PERMISSIONS = {"contents": "read", "id-token": "write"}
FETCH_ACTIONS = {"fetch-apks", "install-chainctl"}
FETCH_EXTERNAL = ("actions/checkout@", "actions/upload-artifact@", "step-security/harden-runner@")
ASSEMBLE_ACTIONS = {"assemble-image", "install-chainctl", "install-op-apko", "stage-packages"}
ASSEMBLE_EXTERNAL = FETCH_EXTERNAL + ("actions/download-artifact@",)
TOKEN_ACTIONS = {"fetch-apks", "install-chainctl", "assemble-image"}
TOKEN_ENV_NAMES = ("HTTP_AUTH", "APKO_AUTH_ENABLED")
FILE_COMMANDS = ("GITHUB_ENV", "GITHUB_OUTPUT", "GITHUB_PATH", "GITHUB_STEP_SUMMARY", "GITHUB_STATE")
PRINT_TOKEN = "print-access-token"
PRINT_TOKEN_SINKS = ("GITHUB_OUTPUT", "GITHUB_ENV")
PRINT_TOKEN_DIRS = (".github/workflows", "actions")
SCRIPT_REF = re.compile(r"GITHUB_ACTION_PATH\}/((?:\.\./)*[A-Za-z0-9_./-]+\.sh)")
JOB_FACTORY_ALLOWED = {
    FETCH_JOB: TOKEN_ACTIONS,
    ASSEMBLE_JOB: TOKEN_ACTIONS,
    "publish": {"install-chainctl"},
    "publish-manifest": {"install-chainctl"},
}
FACTORY_ACTION = re.compile(r"^\./\.factory/actions/([A-Za-z0-9_-]+)$")
INTERPRETER = re.compile(
    r"(?:^|[\s;&|(`])(bash|sh|zsh|python3?|node|perl|ruby|source|eval|make|npm|npx|docker)\b((?:\s+-[A-Za-z]+)*)(?:\s+(\S+))?"
)
DOT_SOURCE = re.compile(r"(?:^|[;&|]\s*)\.\s+\S")
RELATIVE_EXEC = re.compile(r"(?:^|[\s;&|(`])\./(?!\.factory/)")
SHA_PIN = re.compile(r"^[0-9a-f]{40}$")
PRIVILEGED_IF = "needs.plan.outputs.trusted == 'true'"
LOCAL_ACTION = re.compile(r"^\./(?:\.factory/)?actions/([A-Za-z0-9_-]+)$")
SMOKE_STEP_IF = "matrix.has_smoke && matrix.smoke_arch != ''"
PROMOTE_IF_FORBIDDEN = ("always()", "failure()", "cancelled()")

DEFAULT_WORKFLOWS = [
    ".github/workflows/build-images.yaml",
    ".github/workflows/build-images-selftest.yaml",
    ".github/workflows/plan-images-test.yaml",
]
JOB_WORKFLOW = "build-images.yaml"


def load_yaml(path):
    with open(path, encoding="utf-8") as handle:
        return yaml.safe_load(handle)


def action_files(root, name):
    directory = os.path.join(root, "actions", name)
    if not os.path.isdir(directory):
        return None
    collected = []
    for dirpath, _, filenames in os.walk(directory):
        for filename in sorted(filenames):
            collected.append(os.path.join(dirpath, filename))
    return collected


def scan_text(path, text, errors, scope):
    for token in FORBIDDEN_IN_UNPRIVILEGED:
        if token in text:
            errors.append(f"{scope}: references '{token}' ({path})")


def check_uses(value, where, errors):
    if value.startswith("./"):
        return
    if value.startswith("docker://"):
        if ":latest" in value:
            errors.append(f"{where}: image reference uses :latest ({value})")
        return
    if "@" not in value:
        errors.append(f"{where}: uses is not pinned: {value}")
        return
    ref = value.rsplit("@", 1)[1]
    if not SHA_PIN.match(ref):
        errors.append(f"{where}: uses is not pinned to a 40-hex SHA: {value}")


def walk_uses(node, where, errors):
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "uses" and isinstance(value, str):
                check_uses(value, where, errors)
            else:
                walk_uses(value, where, errors)
    elif isinstance(node, list):
        for item in node:
            walk_uses(item, where, errors)


def reached_actions(root, job_nodes, errors):
    """Return the set of local action names reached from the given nodes, recursively."""
    names = set()
    pending = []

    def collect(node):
        if isinstance(node, dict):
            for key, value in node.items():
                if key == "uses" and isinstance(value, str):
                    match = LOCAL_ACTION.match(value)
                    if match:
                        pending.append(match.group(1))
                else:
                    collect(value)
        elif isinstance(node, list):
            for item in node:
                collect(item)

    collect(job_nodes)
    while pending:
        name = pending.pop()
        if name in names:
            continue
        names.add(name)
        files = action_files(root, name)
        if files is None:
            errors.append(f"composite action not found: actions/{name}")
            continue
        for path in files:
            if path.endswith((".yml", ".yaml")):
                try:
                    document = load_yaml(path)
                except yaml.YAMLError as exc:
                    errors.append(f"{path}: cannot parse ({exc})")
                    continue
                collect(document)
    return names


def check_action_contents(root, names, errors):
    for name in sorted(names):
        for path in action_files(root, name) or []:
            rel = os.path.relpath(path, root)
            with open(path, encoding="utf-8", errors="replace") as handle:
                text = handle.read()
            scan_text(rel, text, errors, f"action {name}")
            if path.endswith((".yml", ".yaml")):
                document = load_yaml(path)
                walk_uses(document, rel, errors)
            if ":latest" in text:
                errors.append(f"{rel}: contains a :latest image reference")


def run_scripts(node):
    scripts = []
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "run" and isinstance(value, str):
                scripts.append(value)
            else:
                scripts.extend(run_scripts(value))
    elif isinstance(node, list):
        for item in node:
            scripts.extend(run_scripts(item))
    return scripts


def repo_code_lines(script):
    """Return the lines of a run script that may execute caller repository code."""
    offending = []
    for line in script.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if RELATIVE_EXEC.search(stripped) or DOT_SOURCE.search(stripped):
            offending.append(stripped)
            continue
        for match in INTERPRETER.finditer(stripped):
            name, target = match.group(1), match.group(3) or ""
            if name in ("docker", "eval", "make", "npm", "npx", "source"):
                offending.append(stripped)
                break
            if not target.strip("\"'").startswith(("${GITHUB_ACTION_PATH}", "$GITHUB_ACTION_PATH")):
                offending.append(stripped)
                break
    return offending


def uses_values(node):
    values = []
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "uses" and isinstance(value, str):
                values.append(value)
            else:
                values.extend(uses_values(value))
    elif isinstance(node, list):
        for item in node:
            values.extend(uses_values(item))
    return values


def check_restricted_uses(label, where, value, errors, allowed, external):
    if value.startswith("./"):
        match = FACTORY_ACTION.match(value)
        if not match:
            errors.append(f"{where}: {label} uses a repository action or a path outside .factory: {value}")
        elif match.group(1) not in allowed:
            errors.append(f"{where}: {label} may only use the {sorted(allowed)} factory actions, found {value}")
        return
    if value.startswith("docker://") or not value.startswith(external):
        errors.append(f"{where}: {label} may only use {', '.join(external)} externally, found {value}")


def check_restricted_job(root, where, label, job, names, errors, allowed, external):
    """Checks a job whose steps may hold the Chainguard token: no environment, no secrets,
    only its own factory actions, and no repository code in any run step it reaches."""
    if job.get("environment") is not None:
        errors.append(f"{where}: {label} must not declare an environment")
    if job.get("permissions") != RESTRICTED_PERMISSIONS:
        errors.append(f"{where}: {label} permissions must be exactly {RESTRICTED_PERMISSIONS}, found {job.get('permissions')}")
    if "secrets." in json.dumps(job, sort_keys=True):
        errors.append(f"{where}: {label} references secrets")
    for value in uses_values(job):
        check_restricted_uses(label, where, value, errors, allowed, external)
    for script in run_scripts(job):
        for line in repo_code_lines(script):
            errors.append(f"{where}: {label} run step may execute repository code: {line}")
    for name in sorted(names):
        for path in action_files(root, name) or []:
            arel = os.path.relpath(path, root)
            with open(path, encoding="utf-8", errors="replace") as handle:
                text = handle.read()
            for token in FORBIDDEN_IN_FETCH:
                if token in text:
                    errors.append(f"{where}: action {name} references '{token}' ({arel})")
            if not path.endswith((".yml", ".yaml")):
                continue
            document = load_yaml(path)
            walk_uses(document, arel, errors)
            for value in uses_values(document):
                check_restricted_uses(label, arel, value, errors, allowed, external)
            for script_path in referenced_scripts(path, text):
                if not os.path.isfile(script_path):
                    continue
                srel = os.path.relpath(script_path, root)
                with open(script_path, encoding="utf-8", errors="replace") as handle:
                    script_text = handle.read()
                for token in FORBIDDEN_IN_FETCH:
                    if token in script_text:
                        errors.append(f"{where}: script {srel} invoked by {name} references '{token}'")
            for script in run_scripts(document):
                for line in repo_code_lines(script):
                    errors.append(f"{arel}: run step reached from {label} may execute repository code: {line}")


def check_checkout_order(where, job, errors):
    """A caller checkout (no path) must precede the factory checkout (path .factory).

    Checking out the caller after factory cleans the untracked .factory directory.
    """
    caller_index = None
    factory_index = None
    for index, step in enumerate(job.get("steps") or []):
        if not isinstance(step, dict) or not str(step.get("uses", "")).startswith("actions/checkout@"):
            continue
        path = (step.get("with") or {}).get("path")
        if path == ".factory":
            factory_index = index if factory_index is None else factory_index
        elif path is None and caller_index is None:
            caller_index = index
    if factory_index is not None and caller_index is not None and caller_index > factory_index:
        errors.append(f"{where}: caller checkout must precede the factory checkout")


def check_source_artifact_scope(where, job_id, job, errors):
    if job_id == "packages":
        return
    if "inputs.source_artifact" in json.dumps(job, sort_keys=True):
        errors.append(f"{where}: only the packages job may reference inputs.source_artifact")


def check_smoke_caller(where, job, names, errors):
    """A job that reaches smoke-test must check out the caller repository."""
    if "smoke-test" not in names:
        return
    for step in job.get("steps") or []:
        if not isinstance(step, dict) or not str(step.get("uses", "")).startswith("actions/checkout@"):
            continue
        if (step.get("with") or {}).get("path") is None:
            return
    errors.append(f"{where}: runs smoke-test without a caller checkout")


def local_action_name(step):
    if not isinstance(step, dict):
        return None
    match = LOCAL_ACTION.match(str(step.get("uses", "")))
    return match.group(1) if match else None


def check_smoke_gates_promote(where, job, errors):
    """A promote-image step must follow a smoke-test step that can stop the job."""
    steps = job.get("steps") or []
    smoke_indexes = [index for index, step in enumerate(steps) if local_action_name(step) == "smoke-test"]
    for index, step in enumerate(steps):
        if local_action_name(step) != "promote-image":
            continue
        if not any(smoke < index for smoke in smoke_indexes):
            errors.append(f"{where}: promote-image step is not preceded by a smoke-test step")
        if "continue-on-error" in step:
            errors.append(f"{where}: promote-image step must not set continue-on-error")
        condition = re.sub(r"\s+", "", str(step.get("if", "")))
        for token in PROMOTE_IF_FORBIDDEN:
            if token in condition:
                errors.append(f"{where}: promote-image step if must not contain {token}")
        for smoke in smoke_indexes:
            if "continue-on-error" in steps[smoke]:
                errors.append(f"{where}: smoke-test step must not set continue-on-error")
            if steps[smoke].get("if") != SMOKE_STEP_IF:
                errors.append(
                    f"{where}: smoke-test step if must be exactly \"{SMOKE_STEP_IF}\", found {steps[smoke].get('if')!r}"
                )


def token_file_command_lines(text):
    """Return the lines that pass a token variable to a file command such as GITHUB_ENV."""
    return [
        line.strip()
        for line in text.splitlines()
        if any(name in line for name in TOKEN_ENV_NAMES) and any(cmd in line for cmd in FILE_COMMANDS)
    ]


def check_print_access_token_writes(root, errors):
    for directory in PRINT_TOKEN_DIRS:
        for dirpath, _, filenames in os.walk(os.path.join(root, directory)):
            for filename in sorted(filenames):
                path = os.path.join(dirpath, filename)
                with open(path, encoding="utf-8", errors="replace") as handle:
                    for number, line in enumerate(handle, 1):
                        if PRINT_TOKEN in line and any(sink in line for sink in PRINT_TOKEN_SINKS):
                            errors.append(
                                f"{os.path.relpath(path, root)}:{number}: writes print-access-token output to a file command: {line.strip()}"
                            )


def referenced_scripts(path, text):
    """Shell scripts a composite action invokes through ${GITHUB_ACTION_PATH}, resolved to files."""
    base = os.path.dirname(path)
    return [os.path.normpath(os.path.join(base, match.group(1))) for match in SCRIPT_REF.finditer(text)]


def check_token_file_commands(root, where, job, names, errors):
    """No job step or action it reaches, nor a script that action invokes, may write a
    token variable to a file command. The names may appear in scripts (apko-build.sh
    reads HTTP_AUTH) but never be persisted to the job."""
    for script in run_scripts(job):
        for line in token_file_command_lines(script):
            errors.append(f"{where}: run step writes a token variable to a file command: {line}")
    for name in sorted(names):
        for path in action_files(root, name) or []:
            if not path.endswith((".yml", ".yaml")):
                continue
            arel = os.path.relpath(path, root)
            document = load_yaml(path)
            scripts = run_scripts(document)
            with open(path, encoding="utf-8", errors="replace") as handle:
                text = handle.read()
            for script_path in referenced_scripts(path, text):
                if not os.path.isfile(script_path):
                    errors.append(f"{arel}: invokes a script that does not exist: {os.path.relpath(script_path, root)}")
                    continue
                with open(script_path, encoding="utf-8", errors="replace") as handle:
                    script_text = handle.read()
                for line in token_file_command_lines(script_text):
                    errors.append(f"{os.path.relpath(script_path, root)}: writes a token variable to a file command: {line}")
            for script in scripts:
                for line in token_file_command_lines(script):
                    errors.append(f"{arel}: run step writes a token variable to a file command: {line}")


def check_token_names_outside_allowlist(root, where, job_id, job, names, errors):
    """Jobs outside JOB_FACTORY_ALLOWED and the actions they reach may not name the token variables."""
    text = json.dumps(job, sort_keys=True)
    for token in TOKEN_ENV_NAMES:
        if token in text:
            errors.append(f"{where}: job {job_id} references {token}; only the jobs {sorted(JOB_FACTORY_ALLOWED)} may")
    for name in sorted(names):
        for path in action_files(root, name) or []:
            if not path.endswith((".yml", ".yaml")):
                continue
            with open(path, encoding="utf-8", errors="replace") as handle:
                action_text = handle.read()
            for token in TOKEN_ENV_NAMES:
                if token in action_text:
                    errors.append(f"{where}: action {name} reached by job {job_id} references {token} ({os.path.relpath(path, root)})")


def check_job_workflow(root, path, errors):
    document = load_yaml(path)
    rel = os.path.relpath(path, root)
    if "permissions" in document and document["permissions"] not in ({}, None):
        errors.append(f"{rel}: workflow-level permissions must be absent or {{}}")
    jobs = document.get("jobs") or {}
    if not jobs:
        errors.append(f"{rel}: no jobs found")
    job_nodes = []
    for job_id, job in jobs.items():
        where = f"{rel} job {job_id}"
        if not isinstance(job, dict):
            errors.append(f"{where}: job is not a mapping")
            continue
        job_nodes.append(job)
        check_checkout_order(where, job, errors)
        check_source_artifact_scope(where, job_id, job, errors)
        names = reached_actions(root, job, errors)
        check_smoke_caller(where, job, names, errors)
        check_smoke_gates_promote(where, job, errors)
        check_token_file_commands(root, where, job, names, errors)
        if job_id not in JOB_FACTORY_ALLOWED:
            check_token_names_outside_allowlist(root, where, job_id, job, names, errors)
        if job_id == FETCH_JOB:
            check_restricted_job(root, where, FETCH_JOB, job, names, errors, FETCH_ACTIONS, FETCH_EXTERNAL)
            walk_uses(job, where, errors)
            continue
        if job_id == ASSEMBLE_JOB:
            check_restricted_job(root, where, ASSEMBLE_JOB, job, names, errors, ASSEMBLE_ACTIONS, ASSEMBLE_EXTERNAL)
            walk_uses(job, where, errors)
            continue
        allowed_here = JOB_FACTORY_ALLOWED.get(job_id, set())
        for name in sorted((names & TOKEN_ACTIONS) - allowed_here):
            errors.append(f"{where}: only the fetch-apks, assemble or publish job may reach actions/{name}")
        permissions = job.get("permissions")
        environment = job.get("environment")
        condition = str(job.get("if", ""))
        privileged = environment == "release" and PRIVILEGED_IF in condition
        if privileged:
            if permissions is None or not isinstance(permissions, dict):
                errors.append(f"{where}: privileged job needs explicit permissions")
            else:
                allow_artifact_metadata = job_id in {"publish", "publish-manifest"}
                allowed_permissions = {"contents", "id-token", "attestations"}
                if allow_artifact_metadata:
                    allowed_permissions.add("artifact-metadata")
                invalid_metadata_permission = (
                    allow_artifact_metadata
                    and permissions.get("artifact-metadata") != "write"
                )
                if (
                    permissions.get("contents") != "read"
                    or not set(permissions) <= allowed_permissions
                    or invalid_metadata_permission
                ):
                    expected = "contents: read plus id-token/attestations"
                    if allow_artifact_metadata:
                        expected += " plus artifact-metadata: write"
                    errors.append(f"{where}: privileged permissions must be {expected}, found {permissions}")
        else:
            if environment is not None:
                errors.append(f"{where}: unprivileged job must not declare an environment")
            allowed = [{"contents": "read"}]
            if job_id == "result":
                allowed.append({})
            if permissions not in allowed:
                errors.append(f"{where}: unprivileged permissions must be {{contents: read}}, found {permissions}")
            text = json.dumps(job, sort_keys=True)
            scan_text(rel, text, errors, where)
            check_action_contents(root, names, errors)
        text = json.dumps(job, sort_keys=True)
        if "secrets." in text:
            errors.append(f"{where}: references secrets")
        walk_uses(job, f"{rel} job {job_id}", errors)
    return jobs


SELFTEST_WORKFLOW = "build-images-selftest.yaml"
SELFTEST_GRANT = {"contents": "read", "id-token": "write", "attestations": "write", "artifact-metadata": "write"}


def check_selftest_caller(rel, document, errors):
    for job_id, job in (document.get("jobs") or {}).items():
        uses = job.get("uses", "") if isinstance(job, dict) else ""
        if uses.endswith("build-images.yaml"):
            if job.get("permissions") != SELFTEST_GRANT:
                errors.append(f"{rel} job {job_id}: caller must grant exactly {SELFTEST_GRANT}, found {job.get('permissions')}")
            return
    errors.append(f"{rel}: no job calls build-images.yaml")


def check_other_workflow(root, path, errors):
    rel = os.path.relpath(path, root)
    document = load_yaml(path)
    walk_uses(document, rel, errors)
    if os.path.basename(path) == SELFTEST_WORKFLOW:
        check_selftest_caller(rel, document, errors)
    with open(path, encoding="utf-8") as handle:
        if ":latest" in handle.read():
            errors.append(f"{rel}: contains a :latest image reference")
    for name in sorted(reached_actions(root, document, errors)):
        for action_path in action_files(root, name) or []:
            with open(action_path, encoding="utf-8", errors="replace") as handle:
                if ":latest" in handle.read():
                    errors.append(f"{os.path.relpath(action_path, root)}: contains a :latest image reference")


def main(argv):
    script_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", default=script_root, help="repository root holding actions/")
    parser.add_argument("workflows", nargs="*", help="workflow files, relative to --root")
    args = parser.parse_args(argv)
    root = os.path.abspath(args.root)
    workflows = args.workflows or DEFAULT_WORKFLOWS

    errors = []
    checked_jobs = []
    for workflow in workflows:
        path = os.path.join(root, workflow)
        if not os.path.isfile(path):
            errors.append(f"workflow not found: {workflow}")
            continue
        if os.path.basename(path) == JOB_WORKFLOW:
            jobs = check_job_workflow(root, path, errors)
            checked_jobs.extend(sorted(jobs))
        else:
            check_other_workflow(root, path, errors)
            walk_uses(load_yaml(path), workflow, errors)

    check_print_access_token_writes(root, errors)

    if errors:
        for error in errors:
            print(f"::error::{error}", file=sys.stderr)
        return 1
    print(f"lint passed: jobs {', '.join(checked_jobs)}; workflows {', '.join(workflows)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
