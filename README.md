# openbao-plugin-kms-aws-debian

Debian packaging for OpenBao's `awskms` seal plugin, built from source for
this estate's own registry.

## Why this package exists

OpenBao 2.7.0 moved the `awskms` seal out of the server binary. A 2.7
configuration naming that seal without this plugin installed does not warn
and does not fall back -- it fails the start with `unknown wrapper: awskms`,
which on a host whose seal is this one is a server that never comes back.

Measured against the estate's 2.7.4 binary on 2026-12-24: it mentions
`awskms` 6 times against `transit`'s 1336. A seal mentioned, not
implemented.

## Why it is a package and not an OCI pull

OpenBao 2.7 can fetch a plugin from an OCI registry at boot, with
`plugin_auto_download`. This estate does not, and for a _seal_ the reason is
sharper than for a secrets engine.

- A download happens only when the cached binary is missing or outdated, so
  the steady state is offline -- but `plugin_download_behavior` defaults to
  fatal, so the first boot after a cache loss needs the registry reachable.
  For a seal that sits **on the unseal path**, where by definition nobody is
  present to retry it.
- Auto-download needs the server to have **write access to the plugin
  directory**, which here is owned by `dpkg`. A daemon that can rewrite the
  executables it loads is one step from a compromised daemon to a persistent
  one.
- `ghcr.io` is the dependency the `trivy` mirror was built to remove.

Mirroring the image into the forge's own container registry does not help:
the forge runs on the host being unsealed, so that trades an outside
dependency for a circular one.

## How the source is pinned

Upstream is a **monorepo**: one `go.mod` at the root covering a dozen
plugins, each released under its own prefixed tag. This one is
`kms-aws-v0.1.1`.

Go accepts only a bare semver tag, or one under a subdirectory matching the
module path, so a prefixed tag is neither and the proxy knows **no**
versions for this module -- `@v/list` is empty. So `debian/orig-source.sh`
resolves the tag to a commit with `git ls-remote`, asks the proxy for that
commit, and takes the pseudo-version it answers with. Both are recorded:

`debian/upstream/commit`:

    229bc6b32bc58a1fe971a50edbfef534ad59efe8

`debian/upstream/pseudo-version`:

    v0.0.0-20261026210149-229bc6b32bc5

The bytes still go through `sum.golang.org`, exactly as a tagged version
would, and the script asserts that the commit it asked for is the one the
proxy resolved.

### The vendor component is large, and that is upstream's shape

`go mod vendor` takes the whole main module, and upstream's main module is
the entire collection -- so Azure's SDK, a MongoDB driver and OpenTelemetry
all arrive to build a nineteen-line AWS wrapper. Measured 2026-12-24:

| component     | size     | contents          |
| ------------- | -------- | ----------------- |
| `orig`        | 0.7 MiB  | upstream's source |
| `orig-vendor` | 22.6 MiB | 218 modules       |

Trimming the other plugins out before `go mod vendor` runs would shrink it
and would
also leave `vendor/modules.txt` describing a different module than `go.mod`
does, which `-mod=vendor` refuses. The cost is paid once at fetch time; the
binary is unaffected, because the linker keeps only what is reached.

## Installing and configuring it

The package installs two files:

    /usr/lib/openbao/plugins/openbao-plugin-kms-aws
    /usr/lib/openbao/plugins/openbao-plugin-kms-aws.sha256

**There is no catalog step**, which is where this differs from
`openbao-plugin-secrets-github`. A `kms` plugin is declared in the server
configuration itself, so no token that reaches `sys/plugins/catalog` is
involved. `roles/openbao` templates it:

    plugin "kms" "awskms" {
      command   = "openbao-plugin-kms-aws"
      version   = "0.1.1"
      sha256sum = "<the shipped digest>"
    }

    seal "awskms" {
      region     = "us-east-1"
      kms_key_id = "alias/openbao-seal-homelab"
    }

The second label must match the seal type, and `plugin_directory` must be
set and must exist before the service starts -- a configuration naming a
directory that is not there is refused outright.

### Where the digest comes from

From the package, not from the host:

    cut -d' ' -f1 \
      < /usr/lib/openbao/plugins/openbao-plugin-kms-aws.sha256

`sha256sum` is optional for a `command`-based stanza, so the honest
alternatives were to omit the pin or to derive it on the very host it is
meant to check -- and the second only looks like a check. Computed inside
the build and carried by a signed package, it is covered by the same chain
`apt` already verifies. The build and the `autopkgtest` both assert that it
still describes the binary beside it.

**Upstream's published digest does not apply.** The release's
`0dffe0a159a5bdbe...` covers upstream's own build; this is a different
binary, from a different toolchain, with different link flags.

## Migrating a host onto it

Switching `openbao_seal` from `transit` to `awskms` is a **seal migration**,
not an edit: `bao server -migrate` wants both seals in the configuration and
the **old seal reachable while it runs**. So the host providing the old
transit seal has to stay up for the migration and can only be
decommissioned afterwards.

## Build

    .forgejo/build-check 26.10

The toolchain floor is the series only. Upstream says `go 1.27.0` with a
separate `toolchain go1.27.4`, and the second is advisory under
`GOTOOLCHAIN=local` -- measured 2026-12-24, a probe module carrying both
built cleanly on `go` 1.27.1. So the archive's `golang-1.27` satisfies this,
unlike the sibling package, whose `go` directive is a hard floor.
