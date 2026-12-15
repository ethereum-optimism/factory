# Images catalog (version 2)

`.github/workflows/build-images.yaml` builds and publishes the images a
repository declares in its catalog. The catalog lives at `.github/images.json`
in the calling repository by default. The format is described by
[`schemas/images.v2.schema.json`](../schemas/images.v2.schema.json). A minimal
caller is in [`templates/build-images.yaml`](../templates/build-images.yaml).

Publishing jobs run in the GitHub environment named `release`, so the calling
repository must define that environment and its protection rules. The workflow
has no environment input.

Publishing authenticates to Google Cloud through the `github-release` workload
identity provider. That provider accepts only jobs that run in the `release`
environment, so pull request and other untrusted runs cannot obtain a
publishing credential.

Require the `result` job of the caller run as the single status check. It fails
when any job failed, and when the plan reported work that neither the build nor
the publish job completed.

## Example

```json
{
  "version": 2,
  "registry": "us-docker.pkg.dev/example-project/example-images",
  "shared_paths": ["go.mod", "go.sum"],
  "packages": {
    "tools": {
      "config": "melange/tools.yaml",
      "runner_profile": "standard",
      "archs": ["x86_64", "aarch64"],
      "source": {"repository": "example-org/tools", "ref": "v1.4.0", "path": "src/tools"},
      "use_gha_cache": true,
      "cache_key_files": ["src/tools/go.sum"]
    }
  },
  "images": {
    "api": {
      "builders": {
        "docker": {"context": ".", "dockerfile": "api/Dockerfile", "target": "api"}
      },
      "paths": ["api/**"],
      "smoke": {"commands": ["api --version"], "verify_version": true}
    },
    "worker": {
      "builders": {
        "apko": {
          "needs_packages": ["tools"],
          "tag_prefix": "apko-",
          "configs": [
            {"config": "apko/worker.yaml"},
            {"config": "apko/worker-dev.yaml", "tag_suffix": "-dev"}
          ]
        }
      },
      "paths": ["worker/**"],
      "smoke": {"commands": ["worker --help"]}
    },
    "gateway": {
      "builders": {
        "docker": {"dockerfile": "gateway/Dockerfile"},
        "apko": {"config": "apko/gateway.yaml"}
      },
      "primary": "docker",
      "paths": ["gateway/**"],
      "smoke": {"commands": ["gateway --help"]}
    }
  }
}
```

## Top level

| Field | Required | Meaning |
| --- | --- | --- |
| `version` | yes | Must be `2`. A catalog without `version` is read as legacy (see below). |
| `registry` | when publishing | Registry prefix, no trailing slash. Trusted runs fail when it is missing and there is something to publish. |
| `tag_prefix` | no | Prefix on every published tag. Letters, digits, dot, dash. |
| `default_branch_tags` | no | Alias tags, for example `latest`, published with the sha and ref tags on trusted default-branch runs. Letters, digits, dot, dash only. Default `[]`. See Default branch aliases. |
| `tag_template` | no | Template for the commit tag. Default `{sha}`. See Tag templates. |
| `ref_tag_template` | no | Template for the ref tag. Default `{ref}`. See Tag templates. |
| `reproducible` | no | Builds packages and apko images without the commit and without a signing key, so the same inputs give the same digest. Default `false`. See Reproducible builds. |
| `full_plan_on_default_branch` | no | Plans every image and package on every trusted push to the default branch. Default `false`. See Planning the full catalog on the default branch. |
| `release` | no | Release tag mapping (see below). |
| `shared_paths` | no | Changed-file patterns that plan every image and package. |
| `packages` | no | Melange packages (see below). Names match `^[a-z0-9][a-z0-9._-]*$`. |
| `hooks.pre_build` | no | Repository script run during planning. Its stdout must be `KEY=VALUE` lines, and any other line fails the plan. It runs without `GITHUB_ENV`, `GITHUB_OUTPUT`, `GITHUB_PATH`, `GITHUB_STEP_SUMMARY`, and `GITHUB_STATE` set. The pairs are added to package build environments and to docker build arguments. |
| `apk_registry` | with lock files | APK registry that lock files may reference. See Lock files. |
| `images` | yes | Object keyed by image name. Names match `^[a-z0-9][a-z0-9._-]*$`. |

Patterns: a pattern ending in `/**` matches any file below that directory. Any
other pattern matches exactly one path. A pattern starting with `!` is a
negative pattern that excludes the paths it matches (`!docs/**`,
`!svc/README.md`). A changed file matches a list of patterns when it matches at
least one positive pattern and no negative pattern. A file under only a negated
path therefore selects nothing, and a change set that mixes a negated file with
a positive one still selects through the positive file. A list with only
negative patterns selects nothing. This applies to `paths` and `shared_paths`.

### Release tags

A tag `<image>/v<semver>` plans only that image, and its version is passed to
packages and to `verify_version` smoke tests.

The published ref tag is the sanitized full ref name, the same formula the
existing workflows use. For example `svc/v1.2.3` publishes `svc-v1.2.3`.
Sanitizing replaces every character outside `[a-zA-Z0-9.]` with `-`. Set
`release.publish_tag` to change it (for example `${version}` publishes
`v1.2.3`).

Defaults: `tag_regex` `^([^/]+)/(v.+)$`, `service_match` 1, `version_match` 2,
`publish_tag` `${ref_name}`, `source_ref` `${ref_name}`.

On a release tag the planner sets `VERSION` to the tag's version (for example
`v1.2.3`) for the tagged image. In `build` mode the value is added to
`build_args`, and in `ko` mode it is added to `env`. Either one replaces a
`VERSION` entry from the catalog for that run. `bake` mode does not read
`build_args`, so it gets no `VERSION`. Runs that are not release tags are
unchanged, and catalog values pass through as before.

## Commit and date build arguments

Set `git_build_args: true` on a `build` or `ko` docker builder to receive the
commit being built. The planner adds two values:

- `GIT_COMMIT`: the full SHA the workflow checked out. It is the same SHA used
  for the `sha` tag.
- `GIT_DATE`: the committer date of that commit, as `git show -s --format=%cI`
  prints it: strict ISO 8601 with its offset, for example
  `2026-11-19T13:00:00+01:00`. For UTC commits git writes `+00:00`, not `Z`.

In `build` mode both are added to `build_args`. In `ko` mode both are added to
`env`. Untrusted and trusted runs get them alike. A Dockerfile reads them only
after declaring `ARG GIT_COMMIT` and `ARG GIT_DATE`.

Either value replaces a catalog entry or a `hooks.pre_build` pair with the same
name. The planner reads the commit from the caller checkout, which the plan
job already has with full history. `bake` mode does not read `build_args`, so
`git_build_args: true` with `mode: "bake"` fails the plan. The default is
`false`, and a catalog without the key plans the same matrices as before.

A tag that does not match `tag_regex`, or names an image that is not in the
catalog, plans nothing and succeeds. The planner prints a `::notice::` that
names the tag.

## Packages

Each entry under `packages` describes one melange build. A package is built
once per architecture in `archs`. Untrusted runs build `x86_64` only. Every
event builds a package on the runner that `runner_profile` selects for its
architecture.

| Field | Default | Meaning |
| --- | --- | --- |
| `config` | `melange/<name>.yaml` | Melange configuration path. |
| `runner_profile` | `standard` | `standard` or `large`. Selects the runner per architecture on every event. Builders take the same key, see Images and builders. |
| `source` | none | Repository checked out before the build, with `repository`, `ref`, `path`, `root`. Omit `repository` to check out the calling repository. |
| `source.root` | `true` when `path` is `"."`, else `false` | Builds as if the checkout were the workspace root. The melange configuration, the pipelines directory, `cache_key_files` and the source directory resolve inside the checkout instead of the calling repository. Not valid for the calling repository checkout. |
| `source_submodules` | `"false"` | `"false"`, `"true"`, or `"recursive"`. Submodules of the `source` checkout. |
| `submodules` | `false` | `false`, `true`, or `"recursive"`. Submodules of the calling repository checkout. Only valid when `source` is omitted. Public submodules over https are fetched without credentials. A private submodule needs the app-token mechanism on trusted runs only, and such a package must not depend on it in untrusted runs. |
| `use_gha_cache` | `false` | Restores the melange cache. Saves it only on trusted default-branch runs. |
| `cache_key_files` | `[]` | Files, relative to the workspace, hashed into the cache key. |
| `archs` | `["x86_64", "aarch64"]` | Melange architectures. |
| `cargo_profile` | `{}` | `{trusted, untrusted}` profile names exported to pipelines. |
| `build_env` | `""` | `KEY=VALUE` lines added to the melange environment. |
| `build_version` | `""` | Exported as `GIT_VERSION`. Release tags override it. |
| `env_lockfile` | `""` | melange environment lock file written by `melange lock`. See Lock files. |
| `reproducible` | top-level `reproducible` | Overrides the top-level value for this package. See Reproducible builds. |

A `source` with `repository` set to the calling repository, `path` `"."`, and no `ref` is the calling repository checkout. It plans as an omitted `source`, and its `source_submodules` maps to `submodules`. Legacy v1 catalogs follow the same rule. A `source` with `path` `"."` for any other repository, or with a `ref` on the calling repository, is checked out under `.package-sources/<package>` with `root` set, so the checkout never replaces the calling repository's files. `root: false` with `path` `"."` is rejected.

Package artifacts are named `apks-<package>-<arch>`, and their digests
`apk-digests-<package>-<arch>`. The package build uses no secrets and no OIDC
token.

## Images and builders

`builders` holds one or both of `docker` and `apko`.

`docker`:

- `mode`: `build` (Dockerfile, default), `bake` (bake file), or `ko` (Go package built with ko).
- `context`, `dockerfile`, `target`, `build_args` (object), `bake_file`, `set` (bake variables as `KEY=VALUE` strings).
- `git_build_args`: boolean, default `false`. Passes the commit and its date to the build. See Commit and date build arguments.
- `tag_prefix`: see Tags.
- `archs`: `amd64`, `arm64`. Overrides the image `archs` for this builder only.
- `smoke`: same fields as the image `smoke`. Overrides it for this builder only, see Smoke per builder.
- `runner_profile`: `standard` (default) or `large`, as for packages. Selects
  the runner of this builder's build legs on untrusted runs and of its publish
  legs on trusted runs, per architecture. An apko or ko builder uses one leg,
  which runs on the amd64 runner of the profile.
- `events`: contexts in which the builder is planned. See Builder events.

ko mode fields (`dockerfile`, `target`, `build_args`, `bake_file`, and `set` do
not apply to ko):

- `context`: the Go module directory, relative to the repository root. ko runs from it.
- `importpath`: the Go package to build, relative to `context` (default `./cmd`).
- `ko_config`: a ko configuration file, relative to the repository root, for
  example `.ko.yaml`. Empty (the default) uses ko's own defaults. The base
  image comes from `defaultBaseImage` in that file, as before.
- `go_version_file`: the `go.mod` that selects the Go toolchain, relative to the
  repository root (default `<context>/go.mod`).
- `ldflags`: array of `go build` ldflags values. Each entry is passed as one
  `--ldflags` value. ko splits a value on commas, so entries must not contain commas.
- `env`: array of `KEY=VALUE` strings exported for the ko build. The pairs from
  `hooks.pre_build` are exported too, before these.

Untrusted runs build ko images for `linux/amd64` into a tarball with
`--push=false`, load it into the Docker daemon, and smoke test it. The build
uses no registry login and no credentials. ko pulls its base image anonymously,
the same way a Dockerfile pulls `FROM`.

`apko`:

- `needs_packages`: package names whose APK repositories the build uses.
- `configs`: variants, each `{config, tag_suffix, smoke, allow_packages, lockfile}`. A
  variant with an empty `tag_suffix` is the default variant. Every variant is
  smoke tested against its own digest. Without `configs`, `config` (default
  `apko/<image>.yaml`) is used. See Variants.
- `lockfile`: apko lock file for `config`, written by `apko lock`. With
  `configs`, set `lockfile` on each variant instead. See Lock files.
- `tag_prefix`: see Tags.
- `archs`: `amd64`, `arm64`. Overrides the image `archs` for this builder only.
- `smoke`: same fields as the image `smoke`. Overrides it for this builder only, see Smoke per builder.
- `runner_profile`: `standard` (default) or `large`, as for packages. Selects
  the runner of this builder's build legs on untrusted runs and of its publish
  legs on trusted runs, per architecture. An apko or ko builder uses one leg,
  which runs on the amd64 runner of the profile.
- `events`: contexts in which the builder is planned. See Builder events.

When an image has both builders, `primary` is required. Other image fields:

- `archs`: `amd64`, `arm64`. Defaults to both. Each builder uses its own `archs` when set, otherwise these. Untrusted runs build `amd64` only.
- `paths`: changed-file patterns for pull requests and pushes. Each apko
  variant's `config` file is a changed path of the image too, even when `paths`
  does not list it.
- `smoke`: `commands` (each string split on whitespace into entrypoint and
  arguments), `tests` (runs with exit code and output assertions, see Smoke
  tests), `script` (repository script run with `IMAGE` and `IMAGE_ARCH`),
  `verify_version` (on release tags, a command or test must print the version).
- `default_branch_tags`: overrides the top-level list for this image. An empty array publishes no alias tags for this image.
- `repository`: registry path under `registry`, for example `group/name`.
  Defaults to the image name. See Several versions in one repository.
- `version`: label for the `{version}` tag placeholder, for example `v1.16`.
  Letters, digits, dot, dash, starting with a letter or digit.
- `tag_template`, `ref_tag_template`: override the top-level templates for this
  image. See Tag templates.
- `reproducible`: overrides the top-level value for the apko builder of this
  image. See Reproducible builds.
- `revision_tags`: object with optional `package` and `suffix`. Adds an
  immutable `<version>-r<N>` tag to the apko variants of this image. See
  Revision tags.

Resolution order for each builder's architectures: the builder's `archs`, then
the image `archs`, then both architectures. Example: an image still built with
Docker on amd64 only, while apko already publishes amd64 and arm64:

```json
"widget": {
  "builders": {
    "docker": {"dockerfile": "Dockerfile", "archs": ["amd64"]},
    "apko": {"config": "apko/widget.yaml"}
  },
  "primary": "docker",
  "smoke": {"commands": ["widget --version"]}
}
```

Smoke per builder: a builder's `smoke` replaces the image `smoke` entirely for
that builder, with no merging of fields. Resolution: the builder's `smoke`, else
the image `smoke`, else no smoke. An empty object (`{}` or `{"commands": []}`)
disables smoke for that builder only. An apko variant can override the builder
smoke the same way, see Variants. Example: the apko image puts `mytool` on
PATH while the Dockerfile image ships `/bin/tool`:

```json
"widget": {
  "builders": {
    "docker": {"dockerfile": "Dockerfile", "smoke": {"commands": ["/bin/tool --version"]}},
    "apko": {"config": "apko/widget.yaml", "smoke": {"commands": ["mytool --version"]}}
  },
  "primary": "docker"
}
```

Smoke scripts run from the caller checkout, at the path given in the catalog, on
both untrusted and trusted runs. `IMAGE` is a local tag on untrusted runs, the
staged digest reference (`localhost:<port>/<repository>@sha256:...`) before
publishing on trusted runs, and the published digest reference
(`<registry>/<repository>@sha256:...`) after publishing.

### Smoke tests

`smoke.tests` is an array of runs of the image. Each run is checked for its
exit code and, optionally, for a substring of its output:

| Field | Default | Meaning |
| --- | --- | --- |
| `args` | `[]` | Arguments passed to the image, each one argument with no shell splitting. |
| `entrypoint` | image entrypoint, or `/bin/sh` with `shell` | Entrypoint override (`docker run --entrypoint`). |
| `shell` | none | A command line, run as `<entrypoint> -c <shell>`. Cannot be combined with `args`. |
| `expected_exit` | `0` | Exit code the run must return, 0 to 255. |
| `expected_output` | `""` | Substring that stdout and stderr together must contain. Empty skips the check. |

A test needs at least one of `args`, `entrypoint`, or `shell`. Unknown fields
fail the plan. `commands` keep their behavior: each passes when the entrypoint
can run, whatever its exit code. With `verify_version`, the release version
may be printed by a command or by a test.

```json
"smoke": {
  "tests": [
    {"entrypoint": "/usr/local/bin/geth", "args": ["version"], "expected_output": "Geth"},
    {"shell": "geth --help | head -n 1"},
    {"args": ["--no-such-flag"], "expected_exit": 2, "expected_output": "flag provided but not defined"}
  ]
}
```

### Builder events

`events` is an array of contexts. Each value is one of:

- `pull_request`: pull requests, and merge queue builds (`merge_group`);
- `push`: every push event, including pushes to a branch other than the default branch (those run untrusted);
- `schedule`;
- `release`: runs on a release tag;
- `workflow_dispatch`.

The default is all five, so a builder without `events` is planned in every
context. The context of a run is `release` on a tag ref. Otherwise it is the
event name, with `pull_request`, `pull_request_target`, and `merge_group` all
mapped to `pull_request`. An empty array, an unknown value, or a value that is
not a string fails the plan.

A builder is planned only when its `events` include the context. An image with
no builder planned for the context is skipped without error. Packages are
planned as before, from the images that remain and from changed package files.

The primary builder stays the one named by `primary`, even when it is filtered
out. The other builder keeps the tag prefix it has when both run. For example,
with `primary` set to `docker` and the docker builder filtered out on a push,
the apko builder still publishes `apko-<sha>`:

```json
"api": {
  "builders": {
    "docker": {"dockerfile": "api/Dockerfile", "runner_profile": "large", "events": ["release", "workflow_dispatch"]},
    "apko": {"config": "apko/api.yaml"}
  },
  "primary": "docker",
  "smoke": {"commands": ["api --version"]}
}
```

## Variants

Each entry in `builders.apko.configs` is a variant. A variant has its own apko
configuration, publish leg, digest, multi-arch manifest, provenance attestation,
and tags. Variants are built from the same packages, so a variant with a
different `config` costs one apko assembly, not a rebuild of the packages.

- `smoke`: the variant's smoke test. Resolution: the variant's `smoke`, else the
  builder `smoke`, else the image `smoke`. It replaces the inherited smoke
  entirely, and an empty object disables smoke for that variant. Untrusted runs
  smoke the local amd64 build. Trusted runs smoke the staged amd64 digest
  before publishing, then the pushed digest of every architecture.
  `verify_version` applies on release tags.
- `allow_packages`: package names exempt from the `-slim` guard below. Version
  constraints are ignored. Give a reason for each entry in the PR description.
- Change detection: each variant's `config` file counts as a changed path of
  its image.

The `-slim` guard: when a variant's `tag_suffix` ends in `-slim`, its apko file
must not list `apk-tools`, `busybox`, or a package whose name starts with
`openssl` under `contents.packages`, unless `allow_packages` names it. The
planner fails with an error that names the file and the package. The guard
checks every image of the catalog on every run, and a `-slim` config file that
does not exist also fails the plan. Variants without the `-slim` suffix are not
checked.

Example, with `apko/foo.yaml` (the default variant, which keeps `busybox` and
`apk-tools`) and `apko/foo-slim.yaml` (which lists only `ca-certificates-bundle`
and `foo-bin`):

```json
"foo": {
  "builders": {
    "apko": {
      "needs_packages": ["stack"],
      "configs": [
        {"config": "apko/foo.yaml"},
        {"config": "apko/foo-slim.yaml", "tag_suffix": "-slim"}
      ]
    }
  },
  "paths": ["foo/**"],
  "smoke": {"commands": ["foo --version"], "verify_version": true}
}
```

Both variants inherit `foo --version`. A variant can use its own command:
`{"config": "apko/foo-slim.yaml", "tag_suffix": "-slim", "smoke": {"commands": ["/usr/bin/foo --version"]}}`.
A variant that needs a package from the guard list names it in
`allow_packages`, for example `"allow_packages": ["openssl"]`.

## Lock files

An apko variant's `lockfile` and a package's `env_lockfile` name lock files in
the calling repository. When planned images or packages name lock files, the
`fetch-apks` job downloads every package and repository index they pin into an
apko cache directory and uploads it as the `apk-cache` artifact. The lock files
are read as data, and nothing from the calling repository runs in that job.

`apk_registry` is required when any lock file is set. Lock files are optional
with `apk_registry`: an apko config may omit `lockfile`. Setting it also turns
on an allowlist check in the planner, on every run and for the whole catalog,
not only the planned images. The plan fails, listing every violation, unless:

- every `contents.repositories` and `contents.build_repositories` entry of every
  apko config (after any `@label`) is a local path starting with `/` or `.`, or
  an https URL on `host` under `path_prefix`, and no apko config uses `include`;
- every repository of every melange config's build environment, main test
  environment, and subpackage test environments is a local path or such a URL;
- for an apko config without a `lockfile`, every `contents.runtime_repositories`
  entry is also a local path or such a URL;
- every keyring URL of every apko config, melange build and test
  environment, and lock file is such a URL (local key paths are allowed);
- every lock file and environment lock file exists, is not marked
  `unverified_indexes`, pins every non-local package to such a URL with a
  whole-file `sha256`, and lists only such remote repositories.

URLs with a port, credentials, query, fragment, backslash, encoded dot or slash,
or a `.` or `..` segment are rejected. A melange config that is not in the
checkout (a package built from another repository) fails the check.

Fields:

| Field | Required | Meaning |
| --- | --- | --- |
| `host` | yes | Registry host name, without scheme, port, or path. |
| `path_prefix` | yes | Path every locked URL must start with, beginning and ending with `/`. Matched by whole path segments. |
| `chainguard_identity` | no | Chainguard identity the job assumes with its OIDC token. The token is sent only to `host`. Omit it for an anonymous registry. |
| `redirect_hosts` | no | Hosts the registry may redirect package downloads to, such as blob storage. A leading `*.` matches subdomains only. Default `[]`: redirects off `host` are refused. |
| `environment_prefixes` | no | `https://` URL prefixes, such as `https://packages.wolfi.dev/os`, that the build environment of a melange package without `env_lockfile` may use for its repositories and keyring. Default `[]`. |

`environment_prefixes` lets an unlocked melange package build its environment from a
public repository while the registry stays the only source for apko configs and
for every locked package. A prefix applies only to the `environment` repositories
and keyrings of a melange config whose package has no `env_lockfile`. It never
applies to apko configs, and a package with an `env_lockfile` is checked against
`host` and `path_prefix` alone. Prefixes match whole path segments, as
`path_prefix` does. A change to `apk_registry` plans the full catalog.

The job fails, listing every problem, when:

- a non-local package URL or a remote repository index URL is not https on
  `host` under `path_prefix`, or has a port, credentials, query, or `..`;
- a non-local package has no whole-file `sha256` in its lock (`apko lock` from
  op-apko writes it), or two lock files pin one URL to different digests;
- a lock file records `unverified_indexes`;
- a downloaded package does not match its `sha256`, or a download is redirected
  off `host` to a host that `redirect_hosts` does not name, or redirected twice.

Local packages (`local: true`) are skipped. Untrusted runs fetch `x86_64`
entries only. When `chainguard_identity` is set and a pull request
runs without an OIDC token (from a fork, or opened by Dependabot), the planner
skips the apko builders and the packages with environment lock files, with a
notice for each, and plans the rest. Every apko config under `apk_registry`
reads from the registry, so this covers configs without a lock file too. The plan fails when a lock file is missing from the checkout.

An apko variant with a `lockfile` builds and publishes from the `apk-cache`
artifact with `apko --lockfile --offline --cache-dir --require-strong-checksums`
instead of resolving packages from the network: every package is checked
against the sha256 in the lock, and keys come from the lock. Untrusted builds
run apko in a container without network.

A variant with both `lockfile` and `needs_packages` uses a lock written with
`apko lock --mark-local-packages`, where the packages built in the run are
`local: true` entries with name, version and architecture only. A local key
file passed with `--keyring-append` to read the local repository index is not
embedded in such a lock. Each package leg uploads `apk-digests-<package>-<arch>` with one `<name>=sha256:<hex>` line
per produced `.apk`, and apko accepts a local package only when its whole-file
sha256 is one of those digests (`--local-package`). A local entry without a
digest from this run fails the build.

A package with an `env_lockfile` installs its melange build environment from
the `apk-cache` artifact with `melange build --env-lockfile --offline
--apk-cache-dir --require-strong-checksums`. An environment lock may not contain
local packages. Every package leg signs its packages with a key generated for
that leg and never stored, unless the package is `reproducible`.

Example:

```json
"apk_registry": {
  "host": "apk.example.dev",
  "path_prefix": "/example-org/",
  "chainguard_identity": "0123456789abcdef0123456789abcdef01234567/0123456789abcdef",
  "redirect_hosts": ["*.storage.example.net"]
}
```

## Reproducible builds

By default a build records the commit it ran on. apko writes the commit and the
repository of the checkout to the `org.opencontainers.image.revision` and
`org.opencontainers.image.source` annotations. melange writes the commit into
every package, receives `GIT_COMMIT` and `GIT_DATE`, and signs the packages
with a key generated for the leg. The image digest therefore changes with every
commit and every run, even when the image content is the same.

`"reproducible": true` removes those inputs. It is meant for catalogs that
repackage upstream sources, where the commit of the calling repository is not
part of the software. A repository that builds its own source, or that reads
the revision annotation, keeps the default.

Set it at the top level for every package and apko builder, or on one package
or image. An entry's own value overrides the top-level value. Docker builders
(`build`, `bake`, `ko`) are not affected.

With `reproducible` on a package:

- melange runs with `--git-commit=unknown`, so the commit of the checkout is
  not written into the package or its SBOM;
- `GIT_COMMIT` is forty zeros and `GIT_DATE` is `0`, for a `source` checkout
  too. A commit that the build needs belongs in the melange configuration;
- the package and its `APKINDEX` are not signed, and no key is generated.

With `reproducible` on an image, trusted runs publish its apko variants with
`apko publish --vcs=false`. Annotations declared in the apko configuration are
kept as written. Untrusted builds are local tarballs and are unchanged.

An image is reproducible only when every package in its `needs_packages` is
reproducible too. Unsigned packages are accepted the same way as signed ones: a
variant with a `lockfile` accepts each local package by the whole-file sha256
from its package leg (`--local-package`), and a variant without one already
runs with `--ignore-signatures`.

The build provenance attestation still records the commit and the workflow run
for the published digest. When a later run rebuilds the same digest, it adds
its own attestation to that digest.

Other inputs still change the digest: the catalog names of the packages an
image needs (they are part of the local repository path that apko records),
package versions resolved without a lock file, the tool versions pinned by the
factory revision, and anything the melange pipeline itself makes
non-deterministic.

## Tags

For a builder, the tag prefix is:

- the builder's `tag_prefix` when set;
- otherwise empty for the primary builder, and `<builder>-` (for example
  `apko-`) for the other builder of a dual-builder image.

The full prefix is the top-level `tag_prefix` followed by that value. An
apko-only image that must keep publishing `apko-<sha>` tags sets
`builders.apko.tag_prefix` to `apko-`.

Published tags for a prefix `P`, with the default tag templates:

- `P<commit sha>` and `P<sanitized ref>`. On release tags the sanitized ref is
  the rendered `publish_tag` (see Release tags).
- apko variants append their `tag_suffix` to both tags. With `tag_suffix`
  `-slim`, a commit publishes `<sha>-slim`, the default branch publishes
  `develop-slim` (or `latest-slim` for the alias), and a release publishes
  `<publish_tag>-slim`. With `release.publish_tag` `${version}`, `v1.2.3-slim`.
- Docker images are pushed by digest per architecture, then merged into a
  manifest list under those tags.

### Tag templates

`tag_template` renders the commit tag and `ref_tag_template` renders the ref
tag. Both are set at the top level and can be overridden per image. The
defaults, `{sha}` and `{ref}`, publish the tags described above, so a catalog
without these keys publishes the same tags as before.

| Placeholder | Value |
| --- | --- |
| `{version}` | The image `version`. A template that uses it needs `version` on the image. |
| `{date}` | UTC date of the plan job, `YYYYMMDD`. |
| `{sha12}` | First 12 characters of the commit SHA. |
| `{sha}` | Full commit SHA. |
| `{ref}` | The sanitized ref name, or the rendered `publish_tag` on release tags. |

Outside placeholders a template may contain letters, digits, dot, and dash.
`tag_template` must contain `{sha}` or `{sha12}`, so every commit publishes its
own tag. The builder prefix and the apko variant suffix are added around the
rendered value as for the default tags, and every rendered tag must be a valid
OCI tag (at most 128 characters).

Example: `"tag_template": "{version}-{date}-{sha12}"` with `"version": "v1.16"`
publishes tags such as `v1.16-20261127-0123456789ab`, which match
`(.+)-\d{8}-[0-9a-f]{12}` with the version as the first group.

### Several versions in one repository

Several catalog entries can publish to one registry path by setting the same
`repository`. Each entry is its own image in the catalog, with its own
builders, paths, configuration directory, and smoke test. Because the entries
share tags in one repository:

- each entry must set `version`, and the versions must differ;
- `tag_template` and `ref_tag_template` of each entry must contain `{version}`;
- the entries cannot publish `default_branch_tags`; set
  `"default_branch_tags": []` on each when the top level declares aliases.

The planner fails the run when any of these does not hold.

```json
{
  "version": 2,
  "registry": "us-docker.pkg.dev/example-project/example-images",
  "tag_template": "{version}-{date}-{sha12}",
  "ref_tag_template": "{version}",
  "images": {
    "geth-v1-16": {
      "repository": "example/geth",
      "version": "v1.16",
      "builders": {"apko": {"config": "geth/v1.16/apko.yaml"}},
      "paths": ["geth/v1.16/**"]
    },
    "geth-v1-17": {
      "repository": "example/geth",
      "version": "v1.17",
      "builders": {"apko": {"config": "geth/v1.17/apko.yaml"}},
      "paths": ["geth/v1.17/**"]
    }
  }
}
```

Both entries publish to `example/geth`. A main commit publishes
`v1.16-<date>-<sha12>` and `v1.17-<date>-<sha12>`, and moves the `v1.16` and
`v1.17` ref tags. Release tags still name the catalog entry, for example
`geth-v1-17/v1.17.2`.

### Revision tags

`revision_tags` on an image adds an immutable, readable tag to each of its apko
variants:

```
<version>-r<N><suffix><tag_suffix>
```

- `<version>` is the version of one APK package in the variant's lock file,
  without the APK `-r<N>`. A lock entry `1.17.10_p1-r0` gives `1.17.10_p1`,
  and `8.23.0-r4` gives `8.23.0`. It is never typed in the catalog.
- `r<N>` is the image revision. It starts at `r0` for a version and goes up
  by one each time the published digest differs from the digest of the highest
  existing revision of that version. A new version starts again at `r0`.
- `<suffix>` is `revision_tags.suffix`, and `<tag_suffix>` is the variant's
  `tag_suffix`.

The `-r<N>` of the tag is the revision of the image, not the APK epoch of the
package. An image whose lock file has `curl=8.23.0-r4` is tagged `8.23.0-r0`
the first time, and `8.23.0-r1` when any of its content changes, whether or
not the `curl` package itself changed. The APK revision of every package stays
visible in the lock file and in the SBOM.

```json
"images": {
  "geth-v1-17": {
    "builders": {"apko": {"config": "geth/v1.17/apko.yaml", "lockfile": "geth/v1.17/apko.lock.json", "needs_packages": ["geth-v1-17"]}},
    "revision_tags": {}
  },
  "curl-v8": {
    "repository": "example/curl",
    "version": "v8",
    "builders": {"apko": {"config": "curl/apko.yaml", "lockfile": "curl/apko.lock.json"}},
    "revision_tags": {"package": "curl"}
  },
  "curl-v8-dev": {
    "repository": "example/curl",
    "version": "v8-dev",
    "builders": {"apko": {"config": "curl/apko-dev.yaml", "lockfile": "curl/apko-dev.lock.json"}},
    "revision_tags": {"package": "curl", "suffix": "-dev"}
  }
}
```

With `curl=8.23.0-r4` in both lock files, `example/curl` gets `8.23.0-r0` and
`8.23.0-r0-dev`. The other tags of the images are unchanged.

Both keys are optional, and the presence of `revision_tags` opts the image in:

- `package`: the APK package whose locked version names the tags. When the
  image's `needs_packages` names exactly one package, it defaults to
  `package.name` of that package's melange configuration. Otherwise it is
  required. It may contain one `{stream}` placeholder (see Packages named
  after a version stream).
- `suffix`: appended after `-r<N>`. Images that publish to one `repository`
  and resolve the same package version need different suffixes, or each would
  count the other's tags as its own revisions.

The image needs an apko builder. Docker builders get no revision tags.

A config with a `lockfile` gets its version from that lock file when the plan
runs. A config without a `lockfile` has no version at plan time. Its publish
leg reads the version from the SPDX SBOM that apko wrote for the same leg: the
APK version of `package`, without `-r<N>`, must be the same in every
architecture, or the publish fails. The `revision-tags` job then checks each
version against the tag rules and refuses to tag two entries that share a
repository, version and suffix, whether they are locked or unlocked. Nothing is
tagged for an entry whose version cannot be read.

#### Packages named after a version stream

Some packages carry a version stream in their name, such as `proxy-3.6` for
the 3.6 releases of `proxy`. When a lock refresh moves the image to
`proxy-3.7`, a literal `package` would no longer be in the lock file. Write
the stream as `{stream}` so the catalog entry stays the same:

```json
"revision_tags": {"package": "proxy-{stream}"}
```

- `{stream}` matches a dotted number and nothing else: `3`, `3.6`, `1.37`.
  The rest of the name is matched literally and the whole name must match, so
  `proxy-{stream}` matches `proxy-3.6` but not `proxy-3.6-compat` or
  `proxy-cli-3.6`, and `tool-{stream}-default` matches `tool-1.37-default`
  but not `tool-1.37`.
- `package` takes at most one `{stream}`.
- Exactly one package name in the lock file must match, and it must be the
  same name on every image architecture. No match, or two different names,
  fails the plan and lists the names.

The plan prints the name it resolved, and the version of that package names
the tags: after a move from `proxy-3.6` at `3.6.3` to `proxy-3.7` at `3.7.0`
the image is tagged `3.7.0-r0` with no catalog change.

The planner derives the version on every run, pull requests included, and
prints one `revision tags:` line per variant. It fails the run when:

- the package has no entry in the lock file for the image architectures, or
  several entries for one architecture;
- a `package` with `{stream}` matches several package names;
- the versions differ between architectures (a different APK `-r<N>` alone is
  not a difference);
- the version cannot be part of a tag;
- two opted-in variants share `repository`, version, and suffix.

Tags are written by the `revision-tags` job, which runs once per trusted run
after `publish`, `smoke`, and `published` finished, with the `release`
environment. It does nothing unless the commit of the run is the current tip
of the default branch, so an older run that finishes late does not tag.

Each variant is decided on its own. A variant is tagged only when its publish
leg published a digest and every smoke leg planned for it passed for that
digest. A variant that failed to publish or failed a smoke test is skipped
and logged with `action=skipped`, and the other variants of the run are still
tagged. The job fails when any variant was not tagged, and the run fails with
it, as it already does for the failed publish or smoke leg.

For each variant that passed, the job lists the repository, finds the highest
`<version>-r<N><suffix>`, and:

- tags `r0` when the version has no revision yet;
- does nothing when the highest revision already points at the published
  digest;
- otherwise lists the repository again, refuses to continue for that variant
  when the next tag already exists, tags the next revision, and then checks
  that it resolves to the published digest.

An existing revision tag is never moved. The job logs one line per variant with
the version, the previous tag and digest, the action, and the tag. A failure
of the job fails `result`.

The job is in the concurrency group `revision-tags-<owner>/<repository>` and
is never cancelled while it runs, so one repository has one tag writer at a
time, whichever workflow or run it comes from. A second job waits for the
first. When a third job queues behind them, GitHub cancels the one that was
waiting, and that run fails without tagging.

Revision tags are most useful with `reproducible`, where a rebuild of the same
inputs gives the same digest and therefore no new revision. Without it every
run publishes a new digest and a new revision. A run that is not on the tip
of the default branch, or is cancelled, creates no tag. A later run that
builds the same variants tags whatever is missing: a scheduled or dispatched
full run, or the next push when the catalog sets
`full_plan_on_default_branch`.

The counter lives in the registry tags. A cleanup policy that deletes
revision tags restarts the counter and reuses names, so it must keep them.

### Planning the full catalog on the default branch

By default a push to the default branch plans only what the push changed. A
run that fails, is cancelled, or is replaced while it waits in a concurrency
group then leaves its images unpublished until a schedule or a dispatch
rebuilds them, and a run that finishes after a newer commit landed adds no
revision tags.

```json
{
  "version": 2,
  "reproducible": true,
  "full_plan_on_default_branch": true
}
```

With `full_plan_on_default_branch`, every trusted push to the default branch
plans every image and package, so the next push publishes and tags whatever
an earlier run left behind. Nothing else changes: pull requests, merge
groups, and pushes to other branches plan from their diff, release tags plan
one image, and a dispatch with a `target` plans that image.

Every push then builds the whole catalog, which costs runner time in
proportion to its size. The flag is meant for catalogs that set
`reproducible`: an unchanged image rebuilds to the digest it already has, so
its tags move to the same content and its revision tag stays `unchanged`.

### Default branch aliases

The top-level `default_branch_tags` (or the image's own list) names alias tags such as
`latest`. On a trusted run whose ref is the default branch, each alias is published for
every builder of the image, next to the sha and ref tags: `P<alias>`, with the apko
variant `tag_suffix` appended. For example, a primary docker builder publishes
`latest`, and an apko builder with `tag_prefix` `apko-` publishes `apko-latest`.
Aliases are never published on untrusted runs, on release tags, or on other branches.
Without the key, nothing changes.

## Trusted and untrusted runs

`actions/fork-context` decides the trust level once per run:

- **Trusted** when the event is `push`, `schedule`, or `workflow_dispatch` and the ref is the
  repository default branch, or the event ref is any tag.
- **Untrusted** for everything else: `pull_request`, `pull_request_target`,
  `merge_group`, forks, and dispatches from other branches.

Untrusted runs:

- plan only affected images and packages (the diff against the base, or the
  full catalog when a shared path or the catalog itself changed);
- build `amd64` images locally and smoke test them;
- build `x86_64` packages and the amd64 image builds on the runner their
  `runner_profile` selects;
- run with `contents: read` only, and never reference secrets or an OIDC
  token, except the `fetch-apks` and `assemble` jobs. Both may request an OIDC
  token to authenticate to `apk_registry`, and neither runs code from the
  calling repository.

The `assemble` job builds unlocked apko images (an apko config without a
`lockfile`) under an `apk_registry` with a `chainguard_identity`. It runs on
untrusted runs only, after `packages`, with one leg per such image. The leg
installs chainctl, requests the registry token in the same step that starts
apko, passes it only to the apko process as `HTTP_AUTH`, and uploads the image
archive. The `build` job loads that archive and runs the smoke test unchanged.
A pull request from a fork or a Dependabot pull request has no OIDC token, so the
planner drops its unlocked apko legs and the `assemble` job does not run.

Signatures: an unlocked apko leg is built with `--ignore-signatures` only when
its config installs packages from the same run. Without same-run packages apko
verifies the index signatures against the keyring in the config. A config with a
lock file keeps its existing arguments.

Trusted runs:

- on a default-branch push, plan only the images and packages affected by the
  push, from the event's `before` and `after` commits, with the same rules as
  pull requests (a change to the catalog or a shared path plans the full
  catalog). When the push has no usable `before` commit (a new branch, or a
  commit no longer in the repository), the full catalog is planned;
- with `full_plan_on_default_branch`, plan every image and package on every
  default-branch push instead (see Planning the full catalog on the default
  branch);
- on a schedule, plan every image and package in the catalog. A scheduled
  run is the full rebuild that also catches anything a failed push run left
  unpublished;
- on a workflow dispatch, plan every image and package, or only the `target`
  image (see Dispatching one image);
- build into a local staging registry with the `release` environment: docker
  architectures are built natively and pushed by digest, apko images are
  published for all catalog architectures in one `apko publish`, and ko images
  are published for all catalog architectures in one `ko build --platform`.
  The staging registry runs on the publish runner, bound to `127.0.0.1`, and
  receives no credentials;
- smoke test the staged digest before anything reaches the registry: each
  docker architecture on its native runner, and the amd64 image of apko and ko
  builds (an apko or ko build without amd64 is only smoke tested after
  publishing). A failing smoke test publishes nothing for that leg;
- for an unlocked apko config, check the SPDX SBOMs that apko wrote: every
  package named in `needs_packages` must be the one the melange recipe builds
  at the recipe's `version` and `epoch` in every architecture. A registry
  package that replaced the local one fails the publish. When the image sets
  `revision_tags` with a package read from the SBOM, the version is taken from
  the same SBOM (see Revision tags);
- copy the exact tested digest to the registry with `crane copy`, add the
  tags, copy the `sha256-*` attachment tags (such as the SBOM that ko
  attaches), and fail unless the published manifest and every tag resolve to
  the tested digest (`actions/promote-image`). Then copy by digest the OCI
  referrers of the image and of each of its platform manifests, and fail
  unless every copied referrer names its subject. An
  `application/spdx+json` referrer is not copied when the registry already
  lists one for the same subject, so promoting a digest again does not add a
  second SBOM. An apko image is not published complete unless every platform
  manifest has an `application/spdx+json` referrer. Docker architectures are
  copied by digest
  only, and the manifest job tags the manifest list;
- merge docker manifest lists and attest apko and ko images and manifest lists
  with build provenance;
- smoke test every architecture of the pushed digest (amd64 on the standard
  runner, arm64 on the arm runner), pulling by digest. When a publish leg
  failed, the smoke legs of the images that were published still run;
- add a revision tag to the apko variants of images that set `revision_tags`
  and passed their publish and smoke legs (see Revision tags).

A ko image publishes `<registry>/<repository>` with no path suffix, under the
`<sha_tag>` and `<ref_tag>` tags.

## Dispatching one image

The reusable workflow takes a `target` input: a catalog image name. On a
`workflow_dispatch` run with a non-empty `target`, the planner plans only that
image and the packages it needs, in every context rule that applies otherwise
(trust, builder `events`, architectures). An empty `target` plans the full
catalog. A `target` that is not a catalog image, or a non-empty `target` on any
other event or on a tag ref, fails the plan.

The caller passes its own dispatch input through, as in
[`templates/build-images.yaml`](../templates/build-images.yaml):

```yaml
on:
  workflow_dispatch:
    inputs:
      target:
        type: string
        default: ''
jobs:
  build-images:
    uses: ethereum-optimism/factory/.github/workflows/build-images.yaml@<FULL_SHA>
    with:
      target: ${{ inputs.target || '' }}
```

The reusable workflow also takes a `registry` input. When it is set, it replaces the catalog `registry` for that run, and an empty value keeps the catalog value.

## Source artifact for package builds

The reusable workflow takes two optional inputs that give every package build one file from the same run:

- `source_artifact`: the name of an artifact in the same workflow run that holds exactly one file. Before the melange build, the packages job downloads it into `.source-artifact` inside the package's source directory. The file is then visible inside the build at `/home/build/.source-artifact/<file>`.
- `source_artifact_sha256`: the expected sha256 of that file as 64 lowercase hex characters. When it is set, the packages job logs the digest of the file and fails if it does not match or if the artifact does not hold exactly one file. When it is empty, the file is not checked.

The rules:

- Packages only. Image builds do not receive the file. A Docker image built in `build` or `bake` mode uses a Git context and cannot see it.
- The file is unattested build input. The digest check proves that the file matches the caller's value, and no provenance or signature is recorded for it.
- The name must not be `apk-cache`, and must not start with `apks-`, `apk-digests-`, `assembled-`, `final-`, `pushed-`, `smoke-passed-`, or `revision-version-`. The packages job fails on such a name.
- Artifacts expire. A re-run of failed jobs after the artifact has expired cannot download it, so run the whole workflow again, as with `apk-cache`.
- A package with a `source` checkout receives the file inside that checkout's directory, and the build sees it at the same `/home/build/.source-artifact/<file>` path.
- A melange pipeline that enables a source subpackage (the `-source` package melange builds from the source directory) includes the file in that subpackage as well.

## Workflow outputs

The reusable workflow has one output, `published`: a JSON array with one entry
per apko or ko variant and per docker manifest list that the run published.

| Field | Meaning |
| --- | --- |
| `id` | Publish leg id, for example `api-docker` or `worker-apko-dev`. |
| `image` | Catalog image name. |
| `name` | `<registry>/<repository>`. |
| `ref` | `name:<commit tag>`. |
| `digest` | Published digest, `sha256:...`. |

The output is an empty string on untrusted runs, where the job that sets it
does not run, and `[]` on a trusted run that published nothing. A caller
can add jobs that use it, for example a vulnerability scan of every published
digest:

```yaml
jobs:
  build-images:
    permissions:
      contents: read
      id-token: write
      attestations: write
    uses: ethereum-optimism/factory/.github/workflows/build-images.yaml@<FULL_SHA>
  scan:
    needs: build-images
    if: needs.build-images.outputs.published != '' && needs.build-images.outputs.published != '[]'
    strategy:
      matrix:
        include: ${{ fromJSON(needs.build-images.outputs.published) }}
    runs-on: ubuntu-24.04
    steps:
      - run: echo "scan ${{ matrix.name }}@${{ matrix.digest }}"
```

## SBOMs

Every published image carries an SPDX SBOM in the registry, next to the image.
The workflow stores no SBOM as a workflow artifact.

| Builder | Where the SBOM is | How to read it |
| --- | --- | --- |
| apko | One OCI referrer per architecture, with artifact type `application/spdx+json` and one `application/spdx+json` layer named `sbom-<arch>.spdx.json`. Its subject is the architecture manifest, not the image index. | `oras discover --artifact-type application/spdx+json <name>@<architecture digest>`, then `oras pull <name>@<referrer digest>`. |
| ko | The `sha256-<digest>.sbom` tag that `ko build --sbom=spdx` pushes. | `cosign download sbom <name>@<digest>`. |
| docker | The buildx SBOM attestation in the index of each architecture. | `docker buildx imagetools inspect <name>@<digest> --format '{{ json .SBOM }}'`. |

apko writes the SBOM from the packages it installs, so it lists the Go modules
that op-melange records for Go binaries as `pkg:golang` purls. List the
architecture digests of an apko image with
`crane manifest <name>@<digest> | jq -r '.manifests[].digest'`.

## Legacy catalogs

A catalog without `version` is read as a legacy `images.json` (docker). When
`.github/images.apko.json` exists, it is merged in memory with that file. If
`images.json` is absent but `images.apko.json` exists, the apko file is read
alone.

- An image in both files becomes a dual-builder image with `docker` primary.
- `melange` becomes `packages`, `needs_melange` becomes `needs_packages`,
  `apko_configs` becomes `configs`, and `nexus_paths` join `paths`.
- `mode: ko` becomes a ko builder: `ko_working_directory` becomes `context`,
  `ko_importpath` becomes `importpath` (default `./cmd`), `ko_go_version_file`
  becomes `go_version_file`, and `env` becomes `env`. `ko_config` is set to
  `.ko.yaml` at the repository root, which is where the legacy workflow read
  the ko configuration.
- `shared_<type>_paths` apply to images whose `type` matches.
- Legacy release tags keep the legacy publish formula: legacy release
  configuration that sets `publish_tag` to `${version}` still publishes
  `v1.2.3`. Set `release.publish_tag` explicitly when converting a catalog.

Not supported, and rejected with an error: `apko_images`, `groups`, `mode`
values other than `build`, `bake`, and `ko` in `images.json`, the `env` field
in `images.json` for any mode other than `ko`, `default_runners`, and `runners`
on a melange entry. A version 2 catalog ignores `images.apko.json`.

### Migration note: apko tag prefix in legacy catalogs

Legacy apko images get the tag prefix `apko-` when the legacy `images.json`
declares at least one image, so their tags keep the names the old workflow
published (`apko-<sha>`). When only `images.apko.json` exists, the prefix is
empty, and tags are the canonical `<sha>` and `<ref>` tags. When converting to
version 2, set `builders.apko.tag_prefix` explicitly to keep or drop the
prefix.

## Tests

`actions/smoke-test/smoke-test.test.sh` runs the smoke action against a fake
`docker` to check commands, tests, exit codes, and output assertions, and
`actions/promote-image/promote.test.sh` checks the copy, the digest
verification, the referrer copy, and the skip of an SBOM referrer that the
registry already has against a fake `crane`. The self-test
workflow builds a docker, an apko, and a ko fixture into a staging registry,
smoke tests the staged digest, promotes it to a second local registry, and
smoke tests the copy. For the apko fixture it also runs
`actions/promote-image/check-sbom-referrers.sh`, which fails unless every
platform manifest in the second registry has an SPDX SBOM referrer.
`actions/plan-images/published-output.test.sh` checks the `published` output
built from the plan and the published digests.
`actions/revision-tag/revision-tag.test.sh` checks the revision tag decisions
against a fake `crane`, including a failed sibling image and a tag created by
a second writer between the listing and the write, and the self-test workflow
runs the same script and the same two cases against a local registry. The
self-test workflow also
builds the melange fixtures and their apko image twice with `reproducible`, in
two jobs on two different commits, and fails unless both give the same package
sha256 values and the same image digest. Each of those jobs promotes its
image to a second local registry and fails unless the SBOM referrer there
lists a `pkg:golang/stdlib` purl.
`actions/plan-images/plan-images.test.sh` covers normalization, validation,
tag templates, shared repositories, tag and runner selection, legacy merging, hooks, notices, and change detection.
`scripts/lint-untrusted-permissions.test.sh` runs the lint against the real
files and against planted violations. Both run in the factory self-test
workflows.
