#!/bin/sh
# Release gate 3d, keyless, on a machine of its own: installs the signed bundle as a user would and checks what it installed.
# Pass or fail, nothing is written for another job. It has a job of its own because flatpak deploys a bundle even with
# --no-deploy (Kinefin's check of this, on flatpak 1.14.6, the version of the ubuntu-24.04 runner, and on 1.16.6 and 1.18.4; not
# repeated here), and a deployed bundle can run host triggers: that job holds no write permission, no token and no secret and
# hands nothing on, so that whatever the bundle does when it is deployed cannot choose what a later job trusts.
#   check-flatpak-bundle.sh <KuickShare-<arch>.flatpak> <refs.txt>
# It installs the bundle into a scratch user installation that has only the key embedded in it, and requires the installed app
# commit to be the one refs.txt (the one of the arch) lists for the app ref, and that commit to be signed by the pinned key. The
# bundle is installed natively: the default arch of the host (flatpak --default-arch) must be the arch of the bundle.
# Environment:
#   KUICKSHARE_FLATPAK_ARCH                     the arch of the bundle, one of the release arches of flatpak-lib.sh (required, no default)
#   EXPECT_SHA256_FLATPAK, EXPECT_REFS_SHA256   as finish-flatpak and build-flatpak reported them for that arch
#   GITHUB_SHA                                  the commit of the run; HEAD of the checkout must be exactly it
#   RUNNER_TEMP                                 (optional) where scratch files go, default $TMPDIR, then /tmp
#   SIGNING_PUBKEY                              (optional) the public key, default build/flatpak/signing-key.asc
#   KUICKSHARE_ROOT                             (optional) the checkout whose HEAD is compared
#   KUICKSHARE_FLATPAK_BRANCH                   (optional) stable (default) or beta, as in flatpak-lib.sh: the app ref whose commit refs.txt must list and the bundle must install
# Refuses to run when FLATPAK_GPG_PRIVATE_KEY is set. Needs flatpak, ostree, gpg 2.2+, git. Exit codes: 0 ok, 1 a check failed,
# 2 bad input or the secret is set.
# shellcheck disable=SC2154 # $app_id and $app_ref come from flatpak-lib.sh
set -eu
tools=$(cd "$(dirname "$0")/../.." && pwd)
root=${KUICKSHARE_ROOT:-$tools}
pubkey=${SIGNING_PUBKEY:-$tools/build/flatpak/signing-key.asc}
me=check-flatpak-bundle
scratch=${RUNNER_TEMP:-${TMPDIR:-/tmp}}
tmp=$(mktemp -d "$scratch/bundle.XXXXXX")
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

no_secret
[ $# -eq 2 ] || bad_input "usage: check-flatpak-bundle.sh <KuickShare-<arch>.flatpak> <refs.txt>"
need_arch
need_host_arch
: "${GITHUB_SHA:?}" "${EXPECT_SHA256_FLATPAK:?}" "${EXPECT_REFS_SHA256:?}"
for f in "$1" "$2"; do [ -f "$f" ] || bad_input "$f does not exist"; done
bundle=$(readlink -f "$1")
refs=$(readlink -f "$2")
# the files, before anything reads them
check_sha256 "$bundle" "$EXPECT_SHA256_FLATPAK" "the bundle"
check_sha256 "$refs" "$EXPECT_REFS_SHA256" "refs.txt"
[ "$(git -C "$root" rev-parse HEAD)" = "$GITHUB_SHA" ] || fail "HEAD is not $GITHUB_SHA"
read_refs "$refs" "$arch"
app_commit=$(awk -F'\t' -v r="$app_ref" '$1 == r { print $2 }' "$refs")
printf '%s\n' "$app_commit" | grep -Eq '^[0-9a-f]{64}$' || bad_input "refs.txt has no commit for $app_ref"
mkdir -m 700 "$tmp/gnupg"
GNUPGHOME=$tmp/gnupg
export GNUPGHOME
want_fpr=$(key_fpr "$pubkey")
printf '%s\n' "$want_fpr" | grep -Eq '^[0-9A-F]{40}$' || bad_input "cannot read the fingerprint of $pubkey"
gpg --batch --dearmor < "$pubkey" > "$tmp/public.gpg"

# The bundle as a user gets it, in a user installation of its own that knows no key but the one inside the bundle.
FLATPAK_USER_DIR=$tmp/client
export FLATPAK_USER_DIR
mkdir "$FLATPAK_USER_DIR"
flatpak install --user --noninteractive -y --no-deps --no-related --bundle "$bundle" > "$tmp/install.log" 2>&1 \
    || { sed 's/^/    /' "$tmp/install.log" >&2; fail "the bundle does not install with only the key embedded in it"; }
installed=$(flatpak info --user --show-commit "$app_id") || fail "the bundle installed no $app_id"
[ "$installed" = "$app_commit" ] || fail "the bundle installs the commit $installed, not the listed app commit $app_commit"
# The installed commit must carry a signature of the pinned key. It is pulled into a scratch repository whose only remote knows
# that key, with signature checks on: the exit status decides, and no output (which the commit message of the build could
# imitate) is parsed.
ostree --repo="$tmp/chk" init --mode=archive
ostree --repo="$tmp/chk" remote add --set=gpg-verify=true --gpg-import="$tmp/public.gpg" pinned "file://$tmp/nowhere"
ostree --repo="$tmp/chk" pull-local --remote=pinned --gpg-verify "$FLATPAK_USER_DIR/repo" "$installed" > "$tmp/verify.log" 2>&1 \
    || { sed 's/^/    /' "$tmp/verify.log" >&2; fail "the commit of the bundle is not signed by the pinned key $want_fpr"; }
echo "$me: the bundle installs with only its embedded key, at the listed app commit $app_commit, signed by $want_fpr"
