#!/bin/bash
# Fetch everything the source build needs and write it as an orig tarball plus
# one component, so dpkg-buildpackage builds offline:
#
#   openbao-plugin-kms-aws_<v>.orig.tar.gz
#       upstream's source, as a Go module
#   openbao-plugin-kms-aws_<v>.orig-vendor.tar.gz
#       every dependency, from "go mod vendor"
#
# BUILT FROM SOURCE, NOT REPACKAGED. Upstream publishes release binaries and
# an OCI image, and this package uses neither. OpenBao 2.7 can fetch a plugin
# from an OCI registry at boot, which is exactly the dependency on ghcr.io
# that the trivy mirror was built to remove - so a plugin reaches a host here
# the way every other binary does, as a package from this estate's own
# registry, pinned by version and by checksum. For a SEAL plugin that argument
# is sharper than for a secrets engine: a fetch at boot would sit on the
# unseal path, where by definition nobody is present to retry it.
#
# THE SOURCE AND THE DEPENDENCIES ARE VERIFIED BY GO'S CHECKSUM DATABASE,
# sum.golang.org, which is an append-only public log - a much stronger check
# than a sum fetched from the same place as the file it covers. Their sums, as
# the log gave them, are recorded in debian/upstream/go-sums.
#
# THE RELEASE IS NOT A MODULE VERSION, which is the whole reason this script
# differs from its sibling's. Upstream is a monorepo: one go.mod at the root
# covering a dozen plugins, each released under its own prefixed tag, so this
# one is "kms-aws-v0.1.1". Go accepts only a bare semver tag or one under a
# subdirectory matching the module path, so a prefixed tag is neither and
# "go list -m -versions github.com/openbao/openbao-plugins" returns NOTHING.
# Measured 2026-12-24: the proxy's @v/list for this module is empty.
#
# SO THE TAG IS RESOLVED TO A COMMIT AND THE COMMIT TO A PSEUDO-VERSION. The
# tag names a commit, the proxy will serve any commit as
# v0.0.0-<date>-<abbrev>, and that pseudo-version is covered by the checksum
# database exactly as a tagged one is. Both the tag's commit and the
# pseudo-version it resolved to are recorded under debian/upstream, so a later
# reader can confirm the bytes came from the release they claim to.
#
# THE TOOLCHAIN IS VERIFIED THE SAME WAY, SOMEWHERE ELSE: it is an apt
# package, and where the estate's own golang-1.27 is used it was built by the
# golang-toolchain repository, which fetches the golang.org/toolchain module
# and checks it against that very log before packaging it. So the transparency
# log still covers these bytes; the verification happens once, there, and this
# build needs no network for it.
set -euo pipefail

version="${1:?usage: $0 <upstream-version>}"
here="$(cd "$(dirname "$0")" && pwd)"
out="$here/../.."
module="github.com/openbao/openbao-plugins"
repo="https://github.com/openbao/openbao-plugins.git"
tag="kms-aws-v${version}"
name="openbao-plugin-kms-aws"
work="$(mktemp -d)"
trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT

# WHICH GO, read from debian/control rather than written out here, so the
# toolchain is declared in one place only: apt installs what Build-Depends
# names, this uses what apt installed, and debian/rules reads that same line
# the same way. Ubuntu's versioned golang packages install outside PATH, under
# /usr/lib/go-<x.y>/bin, so the directory has to be named rather than found.
golang_pkg="$(grep -oE '\bgolang-1\.[0-9]+' "$here/control" | head -1 \
    || true)"
if [ -z "$golang_pkg" ]; then
    echo "FATAL: debian/control's Build-Depends names no golang-1.<x>," >&2
    echo "so this script cannot tell which toolchain apt was asked for." >&2
    exit 1
fi
GOROOT="/usr/lib/go-${golang_pkg#golang-}"
if [ ! -x "$GOROOT/bin/go" ]; then
    echo "FATAL: ${golang_pkg} is not installed - no ${GOROOT}/bin/go." >&2
    echo "Install this package's build dependencies first." >&2
    exit 1
fi
export GOROOT
export PATH="$GOROOT/bin:$PATH"
go version >&2

# THE TOOLCHAIN FLOOR IS CHECKED HERE TOO, and not left to the first confusing
# refusal. Unlike the sibling package this floor is satisfied by the archive's
# golang-1.27: upstream's go.mod says "go 1.27.0" and its separate "toolchain"
# line is advisory under GOTOOLCHAIN=local. Measured 2026-12-24, a probe
# module carrying both built cleanly on go 1.27.1. The check stays because
# a bump can raise the directive, and then this says so in one line.
floor="$here/upstream/go-floor"
want="$(sed -n 's/^go \([0-9.]*\)$/\1/p' "$floor" 2>/dev/null || true)"
if [ -n "$want" ]; then
    have="$(go env GOVERSION | sed 's/^go//')"
    oldest="$(printf '%s\n%s\n' "$want" "$have" | sort -V | head -1)"
    if [ "$oldest" != "$want" ]; then
        echo "FATAL: upstream needs go >= $want and $GOROOT is $have." >&2
        exit 1
    fi
fi

export GOPATH="$work/gopath" GOMODCACHE="$work/gopath/pkg/mod"
export GOFLAGS=-modcacherw GOTOOLCHAIN=local
export GOPROXY=https://proxy.golang.org GOSUMDB=sum.golang.org
export SOURCE_DATE_EPOCH
SOURCE_DATE_EPOCH="$(dpkg-parsechangelog -l "$here/changelog" -STimestamp)"

# Reproducible archives, dated from debian/changelog rather than 1970.
pack() { # <directory under $work> <output>
    tar -C "$work" --sort=name --owner=0 --group=0 --numeric-owner \
        --mtime="@$SOURCE_DATE_EPOCH" -cf - "$1" | gzip -n > "$2"
    echo "wrote $(basename "$2")" >&2
}

mkdir -p "$here/upstream"

# THE TAG, RESOLVED WITHOUT CLONING. "^{}" asks for what an annotated tag
# points at; a lightweight tag has no such line, so both are read and the
# dereferenced one wins when present. Measured 2026-12-24: kms-aws-v0.1.1 is
# lightweight and points straight at 229bc6b3.
echo "resolving ${tag}" >&2
refs="$(git ls-remote "$repo" "refs/tags/${tag}" "refs/tags/${tag}^{}")"
commit="$(printf '%s\n' "$refs" | awk '/\^\{\}$/ {print $1}' | head -1)"
if [ -z "$commit" ]; then
    commit="$(printf '%s\n' "$refs" | awk '{print $1}' | head -1)"
fi
if [ -z "$commit" ]; then
    echo "FATAL: ${repo} has no tag ${tag}. Upstream releases each plugin" >&2
    echo "under its own prefixed tag; check the name before working" >&2
    echo "around this - a bare v${version} is some other plugin." >&2
    exit 1
fi
printf '%s\n' "$commit" > "$here/upstream/commit"
echo "upstream commit ${commit}" >&2

# THE COMMIT, AS A MODULE VERSION. The proxy answers a commit query with the
# pseudo-version for it, and serving it is what puts these bytes through the
# checksum database.
echo "fetching ${module}@${commit}" >&2
download="$(go mod download -json "${module}@${commit}")"

pseudo="$(printf '%s' "$download" | sed -n 's/^\t"Version": "\(.*\)",$/\1/p')"
test -n "$pseudo" \
    || { echo "FATAL: the proxy reported no Version." >&2; exit 1; }
printf '%s\n' "$pseudo" > "$here/upstream/pseudo-version"
echo "pseudo-version ${pseudo}" >&2

# THAT THE PSEUDO-VERSION REALLY IS THIS COMMIT, asserted rather than assumed.
# The proxy reports what it resolved in its Origin block, and a mismatch here
# would mean the tarball holds a different tree than the tag names.
#
# THE TRAILING COMMA IS OPTIONAL, which the sibling package's copy of this
# does not allow and which cost a confusing "resolved nothing" on the first
# run here. "Hash" is the last field of the Origin object for a commit query,
# so Go emits it without one; where Origin carries more fields after it, it
# has a comma. Matching both is the fix - a pattern that demands the comma
# reports a mismatch against the empty string and reads like a proxy fault.
got="$(printf '%s' "$download" \
    | sed -n 's/^\t\t"Hash": "\([^"]*\)",\?$/\1/p')"
if [ "$got" != "$commit" ]; then
    echo "FATAL: asked for ${commit} and the proxy resolved" >&2
    echo "${got:-nothing}." >&2
    exit 1
fi

dir="$(printf '%s' "$download" | sed -n 's/^\t"Dir": "\(.*\)",$/\1/p')"
test -n "$dir" || { echo "FATAL: the proxy reported no Dir." >&2; exit 1; }
cp -r "$dir" "$work/${name}-${version}"
chmod -R u+w "$work/${name}-${version}"

printf '%s' "$download" |
    sed -n 's/^\t"\(Path\|Version\|Sum\)": "\(.*\)",$/\2/p' |
    paste - - - > "$here/upstream/go-sums"

# The floor upstream declares, recorded so the check above has something to
# read and so a bump that raises it is visible in the diff rather than only in
# a build failure.
sed -n 's/^\(go [0-9.]*\)$/\1/p' "$work/${name}-${version}/go.mod" \
    | head -1 > "$here/upstream/go-floor"

echo "vendoring dependencies" >&2
# THE ORIG TARBALL IS THE PROXY'S TREE, UNTOUCHED, so the sums recorded in
# debian/upstream/go-sums still describe it. The vendor component is made from
# a copy, because "go mod vendor" writes into the tree it is run in and
# "go build -mod=vendor" holds vendor/modules.txt and go.mod to each other.
#
# IT VENDORS EVERY PLUGIN'S DEPENDENCIES, not just this one's. "go mod vendor"
# takes the whole main module, and upstream's main module is the entire
# collection, so Azure's SDK and a PKCS11 binding arrive here to build a
# nineteen-line AWS wrapper. Trimming the other plugins out of the copy first
# would shrink it and would also leave vendor/modules.txt describing a
# different module than go.mod does, which "-mod=vendor" refuses. The size is
# recorded in README.md; it is paid once, at fetch time, and the binary is
# unaffected because the linker keeps only what is reached.
#
# THE PATCHES ARE APPLIED BEFORE VENDORING, and must be. The series carries
# a bump of golang.org/x/net past four fixed CVEs, and "go build -mod=vendor"
# holds vendor/modules.txt and go.mod to each other - so vendoring the
# unpacked tree would ship the very version the patch exists to replace, and
# applying the patch afterwards would leave go.mod asking for a version
# vendor/ no longer carries. Either way the build refuses.
#
# "patch", NOT "quilt", so this needs nothing beyond the build-essential set
# that is present anyway. dpkg-source applies the same series the same way at
# build time; this only has to produce a tree to vendor from.
cp -r "$work/${name}-${version}" "$work/patched"
if [ -s "$here/patches/series" ]; then
    while read -r pf; do
        case "$pf" in ''|\#*) continue ;; esac
        echo "applying $pf" >&2
        patch -s -p1 -d "$work/patched" < "$here/patches/$pf" || {
            echo "FATAL: $pf does not apply to upstream ${version}." >&2
            echo "A bump usually means a patch needs refreshing or" >&2
            echo "dropping." >&2
            exit 1
        }
    done < "$here/patches/series"
fi
# go mod verify first, so a dependency whose sum does not match the checksum
# database fails here rather than in a build log.
(cd "$work/patched" \
    && go mod verify && go mod vendor && mv vendor "$work/vendor")

pack "${name}-${version}" "$out/${name}_${version}.orig.tar.gz"
pack vendor "$out/${name}_${version}.orig-vendor.tar.gz"
