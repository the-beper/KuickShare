#!/bin/sh
# Release gate 1: the tag names the version the sources have, and the commit is the one the tag points to.
# Usage: check-version.sh [--current | --pre-tag]
# The tag is vX.Y.Z (a release, Flatpak branch stable) or vX.Y.Z-rc.N (a release candidate, N from 1, branch beta). Cargo.toml,
# Cargo.lock and src/shell/CMakeLists.txt say X.Y.Z for both (the shell replaces a core whose version differs from its own, and the
# CMake version takes no suffix); the first <release> of the metainfo says the whole version, with type="development" for a
# candidate, and the history under it follows version-lib.sh (metainfo_problem).
# --current is for a manual run (workflow_dispatch), which has no tag: the version is the one the sources have, the three files
# must agree and HEAD must be GITHUB_SHA. The tag, main and newest-tag checks are skipped, RELEASE_TAG must not be set (exit 2),
# and the output tag is v<first <release> of the metainfo>, which makes the run a candidate run when that entry is a candidate.
# --pre-tag is for the maintainer, before pushing the tag: RELEASE_TAG=vX.Y.Z GITHUB_SHA=$(git rev-parse origin/main) check-version.sh --pre-tag.
# The tag does not exist yet, so the tag-object checks are skipped. HEAD must be GITHUB_SHA, and GITHUB_SHA must be the commit
# refs/heads/main has on origin (git ls-remote, not the local origin/main); the version files (Cargo.toml, Cargo.lock,
# src/shell/CMakeLists.txt, the metainfo) must have no uncommitted changes; the tag must be absent in the clone and on origin; the
# order checks below read the tags of the clone and of origin. Any failure to read origin is a failed check.
# Everything comes from the environment (the workflow passes event data through env:, never into the script text):
#   RELEASE_TAG   the pushed tag (github.ref_name), must be vMAJOR.MINOR.PATCH or vMAJOR.MINOR.PATCH-rc.N; unset with --current
#   GITHUB_SHA    the commit the run is for; HEAD must be exactly it
#   KUICKSHARE_MAIN_REF  (optional) the ref the commit must be an ancestor of, default refs/remotes/origin/main
#   KUICKSHARE_ROOT      (optional) the checkout to check, default the one this script is in
# Anti-downgrade: a release must be above every other release tag by X.Y.Z (version order, sort -V); the candidate tags of other
# versions do not count, so 1.1.1 can be released while 1.2.0-rc.1 is out, on sources where the candidate bump is reverted (a bump
# refuses sources that are at a candidate). A candidate must be above every release tag by X.Y.Z and
# above every candidate tag of the same X.Y.Z by N.
# Promotion: a release X.Y.Z that has candidate tags of X.Y.Z needs .github/workflows/release.yml and build/ to be as they are in the
# newest of them (git diff-tree), so that the release scripts are the ones the last candidate ran; otherwise cut another candidate.
# That candidate must also be a published pre-release on GitHub (gh api repos/$GITHUB_REPOSITORY/releases/tags/<tag>: not a draft,
# prerelease true), so a candidate whose run failed or was never approved cannot be promoted. This needs gh, GH_TOKEN (or gh's own
# login) and GITHUB_REPOSITORY, and any error of the API fails the check. That candidate tag must be in the clone (git fetch --tags).
# Needs all tags and origin/main in the clone (actions/checkout with fetch-depth: 0 and fetch-tags: true).
# Writes "version=X.Y.Z" (the core, also for a candidate: the builds and the VERSION file of the tarball say it), "tag=vX.Y.Z[-rc.N]" and
# "branch=stable|beta" to $GITHUB_OUTPUT when it is set. Exit codes: 0 ok, 1 a check failed, 2 bad input.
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

meta_file=data/io.github.the_beper.KuickShare.metainfo.xml
cargo=$(cargo_v "$root/Cargo.toml")
cmake=$(cmake_v "$root/src/shell/CMakeLists.txt")
metainfo=$(meta_v "$root/$meta_file")
head=$(git -C "$root" rev-parse HEAD)

cand_json=$(mktemp)
cand_err=$(mktemp)
trap 'rm -f "$cand_json" "$cand_err"' EXIT
# order_checks TAGS: the tag against the other tags (TAGS may hold the tag itself). $below is "below " in --pre-tag messages.
order_checks() {
    below=; [ "$pre_tag" = 0 ] || below="below "
    others=$(printf '%s\n' "$1" | awk -v t="$tag" '$0 != t')
    newest=$(printf '%s\n' "$others" | newest_of_release_tags)
    if [ "$branch" = beta ]; then
        [ -z "$newest" ] || core_above "$version" "${newest#v}" || fail "the newest release tag is $newest, not below $tag: a candidate is for a version above every release"
        cand=$(printf '%s\n' "$others" | newest_candidate_of "$version")
        [ -z "$cand" ] || [ "${cand##*-rc.}" -lt "${tag##*-rc.}" ] || fail "the newest candidate of $version is $cand, not below $tag: cut the next candidate instead"
        return 0
    fi
    [ -z "$newest" ] || core_above "$version" "${newest#v}" || fail "the newest release tag is $newest, not $below$tag: a release is never made below an existing one (cut the next version instead)"
    cand=$(printf '%s\n' "$others" | newest_candidate_of "$version")
    [ -z "$cand" ] && return 0
    git -C "$root" rev-parse --verify --quiet "refs/tags/$cand^{commit}" > /dev/null || fail "the candidate $cand is not in the clone: git fetch --tags first"
    drc=0
    git -C "$root" diff-tree --quiet -r "refs/tags/$cand" HEAD -- .github/workflows/release.yml build/ rust-toolchain.toml || drc=$?
    case $drc in
        0) ;;
        1) fail "$tag promotes the candidate $cand, but .github/workflows/release.yml, build/ or rust-toolchain.toml differ from it: the release scripts and toolchain must be the ones the last candidate ran. Cut another candidate ($version-rc.N with version-bump.sh), then promote it" ;;
        *) fail "cannot compare $cand with HEAD (git diff-tree exited $drc)" ;;
    esac
    [ -n "${GITHUB_REPOSITORY:-}" ] || fail "GITHUB_REPOSITORY is not set: it is needed to ask GitHub whether the candidate $cand is a published pre-release"
    gh api "repos/$GITHUB_REPOSITORY/releases/tags/$cand" > "$cand_json" 2> "$cand_err" || { sed 's/^/    /' "$cand_err" >&2; fail "cannot read the release $cand on GitHub: a candidate that was never published cannot be promoted"; }
    python3 -I -c 'import json, sys; r = json.load(open(sys.argv[1])); sys.exit(0 if r.get("tag_name") == sys.argv[2] and r.get("draft") is False and r.get("prerelease") is True else 1)' "$cand_json" "$cand" 2> /dev/null \
        || fail "the release $cand is not a published pre-release (a draft, a release, or another tag): its run did not finish, so it cannot be promoted"
    echo "check-version: $tag promotes $cand: the release scripts are the ones it ran"
}

if [ "$current" = 1 ]; then
    version=$cargo
    printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || fail "Cargo.toml says '$version', not MAJOR.MINOR.PATCH"
    [ "$cmake" = "$version" ] || fail "Cargo.toml says '$version', src/shell/CMakeLists.txt says '$cmake'"
    { tag_ok "v$metainfo" && [ "$(core_of "$metainfo")" = "$version" ]; } || fail "Cargo.toml says '$version', the first <release> of the metainfo is '$metainfo'"
    problem=$(metainfo_problem "$root/$meta_file" "$metainfo")
    [ -z "$problem" ] || fail "$problem"
    [ "$head" = "$GITHUB_SHA" ] || fail "HEAD is $head, the run is for $GITHUB_SHA"
    tag=v$metainfo
    branch=$(branch_of "$tag")
    echo "check-version: manual run, no tag: the sources are version $metainfo (branch $branch), commit $GITHUB_SHA"
else
    tag_ok "$RELEASE_TAG" || { echo "check-version: the tag is not vMAJOR.MINOR.PATCH or vMAJOR.MINOR.PATCH-rc.N" >&2; exit 2; }
    tag=$RELEASE_TAG
    full=${tag#v}
    version=$(core_of "$tag")
    branch=$(branch_of "$tag")
    [ "$cargo" = "$version" ] || fail "Cargo.toml says '$cargo', the tag says '$version'"
    [ "$cmake" = "$version" ] || fail "src/shell/CMakeLists.txt says '$cmake', the tag says '$version'"
    [ "$metainfo" = "$full" ] || fail "the first <release> of the metainfo is '$metainfo', the tag says '$full'"
    problem=$(metainfo_problem "$root/$meta_file" "$full")
    [ -z "$problem" ] || fail "$problem"
    [ "$head" = "$GITHUB_SHA" ] || fail "HEAD is $head, the run is for $GITHUB_SHA"
    if [ "$pre_tag" = 1 ]; then
        origin_refs=$(git -C "$root" ls-remote --refs origin refs/heads/main 'refs/tags/v*') || fail "could not read the refs of origin"
        origin_main=$(printf '%s\n' "$origin_refs" | awk '$2 == "refs/heads/main" { print $1 }')
        [ -n "$origin_main" ] || fail "origin has no refs/heads/main"
        [ "$origin_main" = "$GITHUB_SHA" ] || fail "$GITHUB_SHA is not the main of origin ($origin_main): pass the commit of origin/main, after git fetch"
        [ -z "$(git -C "$root" status --porcelain -- Cargo.toml Cargo.lock src/shell/CMakeLists.txt "$meta_file")" ] || fail "a version file has uncommitted changes: commit or drop them first"
        ! git -C "$root" rev-parse --verify --quiet "refs/tags/$tag" > /dev/null || fail "the tag $tag exists in the clone"
        origin_tags=$(printf '%s\n' "$origin_refs" | sed -n 's|^[0-9a-f]*[[:space:]]*refs/tags/||p')
        ! printf '%s\n' "$origin_tags" | grep -Fqx -- "$tag" || fail "the tag $tag exists on origin"
        # The tag is absent in both places, so none of the tags below is $tag itself.
        order_checks "$(git -C "$root" tag -l 'v*')
$origin_tags"
        echo "check-version: $tag is free, version $full, commit $GITHUB_SHA, version files clean"
    else
        tagged=$(git -C "$root" rev-parse --verify --quiet "refs/tags/$tag^{commit}") || fail "the tag $tag is not in the clone"
        [ "$tagged" = "$GITHUB_SHA" ] || fail "the tag $tag points to $tagged, the run is for $GITHUB_SHA"
        git -C "$root" merge-base --is-ancestor "$GITHUB_SHA" "$main_ref" || fail "$GITHUB_SHA is not on main: merge the release commit to main first"
        order_checks "$(git -C "$root" tag -l 'v*')"
        echo "check-version: $tag is version $full, commit $GITHUB_SHA, on main"
    fi
fi
if [ -n "${GITHUB_OUTPUT:-}" ]; then
    { echo "version=$version"; echo "tag=$tag"; echo "branch=$branch"; } >> "$GITHUB_OUTPUT"
fi
