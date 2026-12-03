#!/bin/sh
# Release check 5, after the publication, on a clean runner: what a user gets, as a user gets it. It writes nothing and
# publishes nothing. The release is public already, so a failure is an alarm and not a block (CONTRIBUTING.md, Releases, When
# a run fails).
#   1. The tag on the remote is still the commit of the run, and gh release verify: GitHub's own attestation of the release and
#      its assets (releases are immutable).
#   2. The assets are downloaded from DOWNLOAD_BASE_URL (for a release the releases/latest/download URL, which the AppImage link of
#      the README uses; for a candidate the URL of its own tag, releases/download/<tag>, because releases/latest stays on the latest
#      stable release) and checked as publish.sh checked them (verify-assets.sh --recheck: SHA256SUMS, the set of files, the tarball
#      VERSION, the .zsync header) and for the build attestation of this commit and tag (gh attestation verify, as publish.sh
#      runs it).
#   3. The Flatpak repository on Pages: its .flatpakrepo carries the pinned public key byte for byte, and the app of the arch of this
#      run (KUICKSHARE_FLATPAK_ARCH) installs from it into an empty user installation (flatpak checks the signature of the commit and
#      summary against that key) at the version of the tag. No gh call after the first flatpak command: the token is dropped before.
# Environment (nothing from the command line):
#   RELEASE_TAG, GITHUB_SHA, GITHUB_REPOSITORY, GH_TOKEN (with attestations: read)
#   KUICKSHARE_FLATPAK_ARCH   the arch whose app is installed from Pages, one of the release arches of flatpak-lib.sh (required, no default)
#   SITE_URL             where Pages serves the Flatpak repository (a release only: a candidate is on no site and ignores it)
#   DOWNLOAD_BASE_URL    where the release files are downloaded from, without a trailing slash: the releases/latest/download
#                        URL of the repository for a release, and .../releases/download/<tag> for a candidate (refused otherwise)
#   A release candidate (tag vX.Y.Z-rc.N) goes through steps 1 and 2, then checks that its release is a published pre-release and not the
#   latest one (GitHub API), and stops: it is on no site, so there is no Flatpak repository to
#   check. KUICKSHARE_FLATPAK_BRANCH (flatpak-lib.sh) must say beta for it, and stable (or be unset) for a release.
#   REPO_REMOTE          (optional) git remote of the repository, default https://github.com/$GITHUB_REPOSITORY.git
#   SIGNING_PUBKEY       (optional) the public key, default build/flatpak/signing-key.asc
#   KUICKSHARE_ROOT      (optional) the checkout the files are checked against, as in verify-assets.sh
#   RUNNER_TEMP          (optional) where scratch files go, default $TMPDIR, then /tmp
# Needs gh, curl, flatpak, gpg, git, sha256sum, sha1sum, tar, python3. Exit codes: 0 ok, 1 a check failed, 2 bad input.
# shellcheck disable=SC2154 # $app_id, $app_ref and $branch come from flatpak-lib.sh
set -eu
tools=$(cd "$(dirname "$0")/../.." && pwd)
pubkey=${SIGNING_PUBKEY:-$tools/build/flatpak/signing-key.asc}
me=post-publish
scratch=${RUNNER_TEMP:-${TMPDIR:-/tmp}}
tmp=$(mktemp -d "$scratch/post-publish.XXXXXX")
cleanup() {
    set +e
    gpgconf --homedir "$tmp/gnupg" --kill all 2> /dev/null
    chmod -R u+w "$tmp" 2> /dev/null
    rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
# shellcheck source=build/release/flatpak-lib.sh
. "$tools/build/release/flatpak-lib.sh"

[ $# -eq 0 ] || bad_input "usage: post-publish.sh (everything comes from the environment)"
need_arch
need_host_arch
: "${RELEASE_TAG:?}" "${GITHUB_SHA:?}" "${GITHUB_REPOSITORY:?}" "${GH_TOKEN:?}" "${DOWNLOAD_BASE_URL:?}"
tag=$RELEASE_TAG
repo=$GITHUB_REPOSITORY
# shellcheck source=build/release/version-lib.sh
. "$tools/build/release/version-lib.sh"
tag_ok "$tag" || bad_input "the tag is not vMAJOR.MINOR.PATCH or vMAJOR.MINOR.PATCH-rc.N"
# A lost KUICKSHARE_FLATPAK_BRANCH must not turn a candidate into a release, or the other way round.
[ "$(branch_of "$tag")" = "$branch" ] || bad_input "$tag is on the Flatpak branch $(branch_of "$tag"), but KUICKSHARE_FLATPAK_BRANCH makes it $branch"
if [ "$branch" = stable ]; then : "${SITE_URL:?}"; fi
printf '%s\n' "$repo" | grep -Eq '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' || bad_input "bad repository name"
version=${tag#v}
download=${DOWNLOAD_BASE_URL%/}
# releases/latest/download stays on the latest stable release: a candidate's files are at the URL of its own tag.
if [ "$branch" = beta ]; then
    case $download in
        */releases/download/"$tag") ;;
        *) bad_input "DOWNLOAD_BASE_URL must end with /releases/download/$tag for the candidate $tag, not $download" ;;
    esac
fi
site_url=${SITE_URL:-}
site_url=${site_url%/}
remote=${REPO_REMOTE:-https://github.com/$repo.git}

tags=$(git ls-remote "$remote" "refs/tags/$tag" "refs/tags/$tag^{}") || fail "cannot read the tag $tag on the remote"
peeled=$(printf '%s\n' "$tags" | awk -v r="refs/tags/$tag^{}" '$2 == r { print $1 }')
direct=$(printf '%s\n' "$tags" | awk -v r="refs/tags/$tag" '$2 == r { print $1 }')
[ "${peeled:-$direct}" = "$GITHUB_SHA" ] || fail "the tag $tag on the remote points to '${peeled:-$direct}', not to $GITHUB_SHA"
gh release verify "$tag" --repo "$repo" > "$tmp/release-verify.log" 2>&1 \
    || { sed 's/^/    /' "$tmp/release-verify.log" >&2; fail "gh release verify $tag failed"; }
echo "$me: the tag is the commit of the run and $tag has a valid release attestation"

mkdir "$tmp/assets"
files=$(release_files) || fail "cannot list the release files"
for name in $files SHA256SUMS; do
    curl -fsSL --retry 3 --retry-all-errors --max-time 600 -o "$tmp/assets/$name" "$download/$name" || fail "cannot download $download/$name"
done
"$tools/build/release/verify-assets.sh" --recheck "$tmp/assets" || fail "the downloaded files are not the release files"
for file in "$tmp/assets"/*; do
    gh attestation verify "$file" --repo "$repo" --cert-identity "https://github.com/$repo/.github/workflows/release.yml@refs/tags/$tag" \
        --source-digest "$GITHUB_SHA" --source-ref "refs/tags/$tag" --deny-self-hosted-runners > "$tmp/attest.log" 2>&1 \
        || { sed 's/^/    /' "$tmp/attest.log" >&2; fail "$(basename "$file") as downloaded has no valid attestation for $GITHUB_SHA and $tag"; }
done
echo "$me: the downloaded files match SHA256SUMS and carry the attestation of this commit and tag"
if [ "$branch" = beta ]; then
    # A candidate is a published pre-release and never the latest release (publish.sh made it so; looked at again as a user sees it).
    gh api "repos/$repo/releases/tags/$tag" > "$tmp/release.json" 2> "$tmp/release.err" || { sed 's/^/    /' "$tmp/release.err" >&2; fail "cannot read the release $tag"; }
    python3 -I -c 'import json, sys; r = json.load(open(sys.argv[1])); sys.exit(0 if r.get("draft") is False and r.get("prerelease") is True else 1)' "$tmp/release.json" \
        || fail "the release $tag is not a published pre-release"
    # No latest release at all (HTTP 404) is fine; any other failure to read it is not.
    if gh api "repos/$repo/releases/latest" > "$tmp/latest.json" 2> "$tmp/latest.err"; then
        latest=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["tag_name"])' "$tmp/latest.json") || fail "cannot read the latest release"
        [ "$latest" != "$tag" ] || fail "the candidate $tag is the latest release: it must stay a pre-release"
    elif ! grep -q 'HTTP 404' "$tmp/latest.err"; then
        sed 's/^/    /' "$tmp/latest.err" >&2
        fail "cannot read the latest release"
    fi
    echo "$me: $tag is a published pre-release and is not the latest release"
fi
# The last gh call: flatpak and the other tools below get no token.
unset GH_TOKEN
if [ "$branch" = beta ]; then
    echo "$me: $tag is a release candidate: it is on no site, so there is no Flatpak repository to check"
    exit 0
fi

# The key a client trusts is the one of the .flatpakrepo it adds: it must be the pinned one, byte for byte (not by fingerprint).
mkdir -m 700 "$tmp/gnupg"
GNUPGHOME=$tmp/gnupg
export GNUPGHOME
gpg --batch --dearmor < "$pubkey" > "$tmp/public.gpg" || bad_input "cannot read $pubkey"
curl -fsSL --retry 3 --retry-all-errors --max-time 120 -o "$tmp/kuickshare.flatpakrepo" "$site_url/kuickshare.flatpakrepo" || fail "cannot download $site_url/kuickshare.flatpakrepo"
[ "$(sed -n 's/^GPGKey=//p' "$tmp/kuickshare.flatpakrepo")" = "$(base64 -w0 < "$tmp/public.gpg")" ] \
    || fail "the GPGKey of $site_url/kuickshare.flatpakrepo is not $(basename "$pubkey") byte for byte"

FLATPAK_USER_DIR=$tmp/client
export FLATPAK_USER_DIR
mkdir "$FLATPAK_USER_DIR"
flatpak remote-add --user kuickshare "$site_url/kuickshare.flatpakrepo" > "$tmp/flatpak.log" 2>&1 \
    || { sed 's/^/    /' "$tmp/flatpak.log" >&2; fail "cannot add the Flatpak repository $site_url"; }
flatpak install --user --noninteractive -y --no-deps --no-related kuickshare "$app_ref" > "$tmp/flatpak.log" 2>&1 \
    || { sed 's/^/    /' "$tmp/flatpak.log" >&2; fail "the app does not install from $site_url"; }
deploy=$(flatpak info --user --show-location "$app_id") || fail "the app installed from $site_url is not in the user installation"
metainfo=$deploy/files/share/metainfo/$app_id.metainfo.xml
[ -f "$metainfo" ] || fail "the installed app has no metainfo at $metainfo"
installed=$(awk '/<release / && !d { v = $0; sub(/.*version="/, "", v); sub(/".*/, "", v); print v; d = 1 }' "$metainfo")
[ "$installed" = "$version" ] || fail "the app installed from $site_url is version '$installed', not $version"
echo "$me: the app installs from $site_url at version $version"
