#!/bin/sh
# Release gate 1: the tag names the version the sources have, and the commit is the one the tag points to.
# Usage: check-version.sh [--current | --pre-tag]
# --current is for a manual run (workflow_dispatch), which has no tag: the version is the one the sources have, the three files
# must agree and HEAD must be GITHUB_SHA. The tag, main and newest-tag checks are skipped, RELEASE_TAG must not be set (exit 2),
# and the output tag is v<version>.
# --pre-tag is for the maintainer, before pushing the tag: RELEASE_TAG=vX.Y.Z GITHUB_SHA=$(git rev-parse origin/main) check-version.sh --pre-tag.
# The tag does not exist yet, so the tag-object checks are skipped. HEAD must be GITHUB_SHA, and GITHUB_SHA must be the commit
# refs/heads/main has on origin (git ls-remote, not the local origin/main); the version files (Cargo.toml, Cargo.lock,
# src/shell/CMakeLists.txt, the metainfo) must have no uncommitted changes; the tag must be absent in the clone and on origin; the
# newest release tag, of the clone and of origin, must be below the version. Any failure to read origin is a failed check.
# Everything comes from the environment (the workflow passes event data through env:, never into the script text):
#   RELEASE_TAG   the pushed tag (github.ref_name), must be vMAJOR.MINOR.PATCH; unset with --current
#   GITHUB_SHA    the commit the run is for; HEAD must be exactly it
#   KUICKSHARE_MAIN_REF  (optional) the ref the commit must be an ancestor of, default refs/remotes/origin/main
#   KUICKSHARE_ROOT      (optional) the checkout to check, default the one this script is in
# Anti-downgrade: RELEASE_TAG must also be the newest vMAJOR.MINOR.PATCH tag of the clone (version order, sort -V).
# Other v* tags (a prerelease such as v1.6.0-rc.1 can sort above v1.6.0 in that order) are not releases here and do not count.
# Needs all tags and origin/main in the clone (actions/checkout with fetch-depth: 0 and fetch-tags: true).
# Writes "version=X.Y.Z" and "tag=vX.Y.Z" to $GITHUB_OUTPUT when it is set. Exit codes: 0 ok, 1 a check failed, 2 bad input.
set -eu
root=${KUICKSHARE_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}
main_ref=${KUICKSHARE_MAIN_REF:-refs/remotes/origin/main}
fail() { echo "check-version: $*" >&2; exit 1; }
# shellcheck source=build/release/version-lib.sh
. "$(dirname "$0")/version-lib.sh"

usage="check-version: usage: check-version.sh [--current | --pre-tag]"
current=0
pre_tag=0
case ${1-} in
    "") ;;
    --current) current=1; shift ;;
    --pre-tag) pre_tag=1; shift ;;
    *) echo "$usage" >&2; exit 2 ;;
esac
[ $# -eq 0 ] || { echo "$usage" >&2; exit 2; }
if [ "$current" = 1 ]; then
    [ -z "${RELEASE_TAG+x}" ] || { echo "check-version: --current is for a run without a tag, but RELEASE_TAG is set" >&2; exit 2; }
else
    : "${RELEASE_TAG:?set RELEASE_TAG to the tag}"
fi
: "${GITHUB_SHA:?set GITHUB_SHA to the commit}"

printf '%s\n' "$GITHUB_SHA" | grep -Eq '^[0-9a-f]{40}$' || { echo "check-version: GITHUB_SHA is not a full commit id" >&2; exit 2; }

cargo=$(cargo_v "$root/Cargo.toml")
cmake=$(cmake_v "$root/src/shell/CMakeLists.txt")
metainfo=$(meta_v "$root/data/io.github.the_beper.KuickShare.metainfo.xml")
head=$(git -C "$root" rev-parse HEAD)

if [ "$current" = 1 ]; then
    version=$cargo
    printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || fail "Cargo.toml says '$version', not MAJOR.MINOR.PATCH"
    [ "$cmake" = "$version" ] || fail "Cargo.toml says '$version', src/shell/CMakeLists.txt says '$cmake'"
    [ "$metainfo" = "$version" ] || fail "Cargo.toml says '$version', the first <release> of the metainfo is '$metainfo'"
    [ "$head" = "$GITHUB_SHA" ] || fail "HEAD is $head, the run is for $GITHUB_SHA"
    tag=v$version
    echo "check-version: manual run, no tag: the sources are version $version, commit $GITHUB_SHA"
else
    printf '%s\n' "$RELEASE_TAG" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$' || { echo "check-version: the tag is not vMAJOR.MINOR.PATCH" >&2; exit 2; }
    tag=$RELEASE_TAG
    version=${tag#v}
    [ "$cargo" = "$version" ] || fail "Cargo.toml says '$cargo', the tag says '$version'"
    [ "$cmake" = "$version" ] || fail "src/shell/CMakeLists.txt says '$cmake', the tag says '$version'"
    [ "$metainfo" = "$version" ] || fail "the first <release> of the metainfo is '$metainfo', the tag says '$version'"
    [ "$head" = "$GITHUB_SHA" ] || fail "HEAD is $head, the run is for $GITHUB_SHA"
    if [ "$pre_tag" = 1 ]; then
        origin_refs=$(git -C "$root" ls-remote --refs origin refs/heads/main 'refs/tags/v*') || fail "could not read the refs of origin"
        origin_main=$(printf '%s\n' "$origin_refs" | awk '$2 == "refs/heads/main" { print $1 }')
        [ -n "$origin_main" ] || fail "origin has no refs/heads/main"
        [ "$origin_main" = "$GITHUB_SHA" ] || fail "$GITHUB_SHA is not the main of origin ($origin_main): pass the commit of origin/main, after git fetch"
        [ -z "$(git -C "$root" status --porcelain -- Cargo.toml Cargo.lock src/shell/CMakeLists.txt data/io.github.the_beper.KuickShare.metainfo.xml)" ] || fail "a version file has uncommitted changes: commit or drop them first"
        ! git -C "$root" rev-parse --verify --quiet "refs/tags/$tag" > /dev/null || fail "the tag $tag exists in the clone"
        origin_tags=$(printf '%s\n' "$origin_refs" | sed -n 's|^[0-9a-f]*[[:space:]]*refs/tags/||p')
        ! printf '%s\n' "$origin_tags" | grep -Fqx -- "$tag" || fail "the tag $tag exists on origin"
        # The tag is absent in both places, so the newest tag is never $tag itself.
        newest=$(printf '%s\n%s\n' "$(newest_release_tag "$root")" "$origin_tags" | newest_of_release_tags)
        [ -z "$newest" ] || [ "$(printf '%s\n%s\n' "${newest#v}" "$version" | sort -V | tail -1)" = "$version" ] || fail "the newest release tag is $newest, not below $tag: cut the next version instead"
        echo "check-version: $tag is free, version $version, commit $GITHUB_SHA, version files clean"
    else
        newest=$(newest_release_tag "$root")
        tagged=$(git -C "$root" rev-parse --verify --quiet "refs/tags/$tag^{commit}") || fail "the tag $tag is not in the clone"
        [ "$tagged" = "$GITHUB_SHA" ] || fail "the tag $tag points to $tagged, the run is for $GITHUB_SHA"
        git -C "$root" merge-base --is-ancestor "$GITHUB_SHA" "$main_ref" || fail "$GITHUB_SHA is not on main: merge the release commit to main first"
        [ "$newest" = "$tag" ] || fail "the newest release tag is $newest, not $tag: a release is never made below an existing one (cut the next version instead)"
        echo "check-version: $tag is version $version, commit $GITHUB_SHA, on main"
    fi
fi
if [ -n "${GITHUB_OUTPUT:-}" ]; then
    { echo "version=$version"; echo "tag=$tag"; } >> "$GITHUB_OUTPUT"
fi
