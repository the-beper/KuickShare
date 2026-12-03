#!/bin/sh
# Release gate 3c, keyless, on a machine of its own. Trusts nothing the signing job returned: it checks, with the public key
# only, that the signed repository is the prepared one plus signatures, and then writes the site as a tar archive for
# publish.sh, and the bundle of the release made from the signed repository. Nothing is pushed.
#   finish-flatpak-repo.sh <prepared.tar> <sign-list.txt> <signed-repo.tar> <refs-dir> <out-dir>
#                          writes <out-dir>/KuickShare-<arch>.flatpak for every release arch and, for the branch stable, <out-dir>/site.tar (a
#                          candidate has no site); <refs-dir> holds <arch>/refs.txt for every release arch (flatpak-lib.sh, read_refs_dir)
# What it checks:
#   - the files against the hashes the earlier jobs reported; plain files and directories only; the sign list against
#     the refs.txt of the builds;
#   - the signed repository has the same refs as the prepared one, with the same commits (so exactly the commits of the list
#     were signed, and no ref or commit was added, moved or dropped), and the sign list is on it;
#   - against gh-pages itself (a read-only clone at the base the build started from, which the prepare job is not
#     trusted for): every ref that is not on the sign list is as published, none was dropped, none is new, and every
#     listed ref continues its published commit and is dated between it and an hour after now, and every unlisted head
#     has the commit and signature files of gh-pages; every listed commit says it belongs to its own ref
#     (ostree.ref-binding), the appstream ones have the metadata keys, subject and empty body of an honest run, and
#     repo/ has only the entries ostree writes at its top and only ostree files below;
#   - the files of the site outside repo/ are exactly what build/flatpak/write-site-files.sh writes for SITE_URL and the key;
#   - no file of the signed repository differs from the prepared one except the summary files and the signatures of the
#     listed commits (no other object, no stray file, no config change);
#   - a client that has only signing-key.asc accepts the summary and every listed commit (flatpak remote-add, remote-ls,
#     install --no-deploy for every app ref of an arch the host runs; for every listed ref an ostree pull with commit and summary signatures checked);
#   - the GPGKey of the .flatpakrepo and the .flatpakref is exactly that key;
#   - the bundle of every arch is built from the signed repository with that key embedded (flatpak build-bundle, runtime repository
#     Flathub), and building them changes no file of the repository. Installing it is check-flatpak-bundle.sh, in a job of its own.
# Environment:
#   EXPECT_PREPARED_SHA256, EXPECT_SIGNLIST_SHA256, EXPECT_SIGNED_SHA256   as prepare-flatpak and sign-flatpak reported them
#   EXPECT_REFS_SHA256_<ARCH>  for every release arch (X86_64), as its build-flatpak leg reported it
#   SITE_URL                 where Pages serves the site (the files outside repo/ are compared with what is written for it)
#   GITHUB_REPOSITORY        owner/name, to find gh-pages (or PAGES_REMOTE: the git URL)
#   EXPECT_BASE_SHA          the gh-pages commit the build started from ("-" when there was none); passed on to the output
#   GITHUB_SHA               the commit of the run; HEAD of the checkout must be exactly it
#   RUNNER_TEMP              where scratch files go (default $TMPDIR, then /tmp)
#   SIGNING_PUBKEY           (optional) the public key, default build/flatpak/signing-key.asc
#   KUICKSHARE_ROOT          (optional) the checkout whose HEAD is compared
#   KUICKSHARE_FLATPAK_BRANCH  (optional) stable (default) or beta, as in flatpak-lib.sh: the ref of the build and of the sign list must be
#                            of that branch, the bundle is made for it, and a candidate (beta) reads no gh-pages and writes no site archive
# Refuses to run when FLATPAK_GPG_PRIVATE_KEY is set. Writes site_sha256= (stable only), flatpak_sha256_<arch>= for every release arch and base_sha= to $GITHUB_OUTPUT when it is set.
# Needs flatpak, ostree, gpg 2.2+, git, tar, base64, diff. Exit codes: 0 ok, 1 a check failed, 2 bad input or the secret is
# set, 3 gh-pages is not at the base of the build.
set -eu
tools=$(cd "$(dirname "$0")/../.." && pwd)
root=${KUICKSHARE_ROOT:-$tools}
pubkey=${SIGNING_PUBKEY:-$tools/build/flatpak/signing-key.asc}
me=finish-flatpak-repo
scratch=${RUNNER_TEMP:-${TMPDIR:-/tmp}}
tmp=$(mktemp -d "$scratch/finish.XXXXXX")
cleanup() {
    set +e
    gpgconf --homedir "$tmp/gnupg" --kill all 2> /dev/null
    rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
# shellcheck source=build/release/flatpak-lib.sh
. "$tools/build/release/flatpak-lib.sh"

no_secret
[ $# -eq 5 ] || bad_input "usage: finish-flatpak-repo.sh <prepared.tar> <sign-list.txt> <signed-repo.tar> <refs-dir> <out-dir>"
: "${GITHUB_SHA:?}" "${EXPECT_PREPARED_SHA256:?}" "${EXPECT_SIGNLIST_SHA256:?}" "${EXPECT_SIGNED_SHA256:?}" "${EXPECT_BASE_SHA:?}"
: "${SITE_URL:?}"
remote=${PAGES_REMOTE:-https://github.com/${GITHUB_REPOSITORY:?}.git}
printf '%s\n' "$EXPECT_BASE_SHA" | grep -Eq '^(-|[0-9a-f]{40})$' || bad_input "EXPECT_BASE_SHA is not a commit or -"
[ "$(git -C "$root" rev-parse HEAD)" = "$GITHUB_SHA" ] || fail "HEAD is not $GITHUB_SHA"
for f in "$1" "$2" "$3"; do [ -f "$f" ] || bad_input "$f does not exist"; done
[ -d "$4" ] || bad_input "$4 does not exist"
prepared=$(readlink -f "$1")
signlist=$(readlink -f "$2")
signed=$(readlink -f "$3")
refs_dir=$(readlink -f "$4")
mkdir -p "$5"
out=$(cd "$5" && pwd)
mkdir -m 700 "$tmp/gnupg"
GNUPGHOME=$tmp/gnupg
export GNUPGHOME

# ---- the files ----
check_sha256 "$prepared" "$EXPECT_PREPARED_SHA256" "the prepared site"
check_sha256 "$signlist" "$EXPECT_SIGNLIST_SHA256" "the sign list"
check_sha256 "$signed" "$EXPECT_SIGNED_SHA256" "the signed repository"
read_refs_dir "$refs_dir"
refs=$tmp/refs.merged
[ "$base" = "$EXPECT_BASE_SHA" ] || bad_input "refs.txt says the build started from $base, not from $EXPECT_BASE_SHA"
tar_safe "$prepared" site
tar_safe "$signed" repo
mkdir "$tmp/prepared" "$tmp/signed"
tar -xf "$prepared" -C "$tmp/prepared" --no-same-owner
tar -xf "$signed" -C "$tmp/signed" --no-same-owner
site=$tmp/prepared/site
new=$tmp/signed/repo
old=$site/repo
[ -d "$old/objects" ] && [ -d "$new/objects" ] || bad_input "the prepared site or the signed archive has no ostree repository"
for r in "$old" "$new"; do mkdir -p "$r/refs/heads" "$r/refs/mirrors" "$r/refs/remotes" "$r/tmp"; done
read_signlist "$signlist" "$refs"

# ---- the signed repository is the prepared one plus signatures ----
ref_map "$old" > "$tmp/refs.old"
ref_map "$new" > "$tmp/refs.new"
[ -s "$tmp/refs.old" ] || fail "the prepared repository has no ref"
cmp -s "$tmp/refs.old" "$tmp/refs.new" || { diff "$tmp/refs.old" "$tmp/refs.new" >&2 || true; fail "the signed repository has other refs or commits than the prepared one"; }
while IFS=$tab read -r ref commit; do
    grep -qxF "$ref $commit" "$tmp/refs.new" || fail "$ref is not at the listed commit $commit in the signed repository"
done < "$signlist"
ostree --repo="$new" fsck --quiet > "$tmp/fsck.log" 2>&1 || { sed 's/^/    /' "$tmp/fsck.log" >&2; fail "ostree fsck of the signed repository failed"; }
while IFS=$tab read -r ref commit; do
    check_binding "$new" "$ref" "$commit"
    check_appstream_commit "$new" "$ref" "$commit"
done < "$signlist"

no_deltas "$old"
no_deltas "$new"
check_repo_entries "$old"
check_repo_entries "$new"
# ---- against gh-pages: the prepared repository is not trusted for what the build did not make ----
check_pages_base "$new"
check_repo_paths "$old"
check_repo_paths "$new"
# The only files that may be new, changed or gone: the summary files and the signatures of commits.
allowed='^\./(summary|summary\.sig|summary\.idx|summary\.idx\.sig)$|^\./summaries/[^/]+$'
while IFS=$tab read -r ref commit; do printf './objects/%s/%s.commitmeta\n' "$(printf '%s' "$commit" | cut -c1-2)" "${commit#??}"; done < "$signlist" > "$tmp/files.signatures"
for r in old new; do
    case $r in old) d=$old ;; *) d=$new ;; esac
    (cd "$d" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum > "$tmp/files.$r")
done
# Lines are "hash  ./path": a path that is in one list only, or with another hash, shows up as a line of the diff.
diff "$tmp/files.old" "$tmp/files.new" | sed -n 's/^[<>] [0-9a-f]\{64\}  //p' | LC_ALL=C sort -u > "$tmp/files.changed"
if bad=$(grep -Ev "$allowed" "$tmp/files.changed" | grep -vxF -f "$tmp/files.signatures"); then
    printf '%s\n' "$bad" | sed 's/^/    /' >&2
    fail "the signed repository differs from the prepared one in files that are not summary files or signatures of the listed commits"
fi
echo "$me: the signed repository is the prepared one plus $(wc -l < "$tmp/files.changed") summary and signature files"

# ---- the key ----
want_fpr=$(key_fpr "$pubkey")
printf '%s\n' "$want_fpr" | grep -Eq '^[0-9A-F]{40}$' || bad_input "cannot read the fingerprint of $pubkey"
gpg --batch --dearmor < "$pubkey" > "$tmp/public.gpg"
# Byte for byte, not by fingerprint: the same key with other packets (a subkey stripped, extra ones) would pass a fingerprint
# check and could stop new clients from verifying.
want_gpgkey=$(base64 -w0 < "$tmp/public.gpg")
for f in kuickshare.flatpakrepo kuickshare.flatpakref; do
    [ "$(sed -n 's/^GPGKey=//p' "$site/$f")" = "$want_gpgkey" ] || fail "the GPGKey of $f is not $(basename "$pubkey") ($want_fpr) byte for byte"
done

# Everything outside the repository is what publish-repo.sh writes for this URL and this key, and nothing else (no extra file,
# no changed .flatpakrepo, .flatpakref, icon or .nojekyll).
mkdir "$tmp/expected"
GPG_KEY_B64=$want_gpgkey "$tools/build/flatpak/write-site-files.sh" "$tmp/expected" "$SITE_URL"
diff -r -x repo "$site" "$tmp/expected" > "$tmp/site.diff" 2>&1 || { sed 's/^/    /' "$tmp/site.diff" >&2; fail "the files of the site outside repo/ are not the ones publish-repo.sh writes"; }

# ---- check it as a client would: only the public key, a keyring of its own ----
FLATPAK_USER_DIR=$tmp/client
export FLATPAK_USER_DIR
mkdir "$FLATPAK_USER_DIR"
flatpak remote-add --user --gpg-import="$tmp/public.gpg" verify "file://$new"
flatpak remote-ls --user verify > /dev/null
# Only the refs of the arches this host runs are installed: flatpak may refuse another arch's ref (inferred), and a release must not depend
# on it. Those refs still get the signature-checked ostree pull below, and check-bundle and post-publish install every arch natively.
supported=$(flatpak --supported-arches) || bad_input "flatpak --supported-arches failed"
installed=0
while read -r ref; do
    ref_arch=$(printf '%s\n' "$ref" | cut -d/ -f3)
    if ! printf '%s\n' "$supported" | grep -qxF "$ref_arch"; then
        echo "$me: $ref is not installed here: this host does not run $ref_arch; its signatures are checked by the pull below"
        continue
    fi
    # Not the loop's input: a client that reads stdin would end the loop.
    flatpak install --user --noninteractive -y --no-deps --no-related --no-deploy verify "$ref" < /dev/null
    installed=$((installed + 1))
done < "$tmp/ref.names"
# A host that runs none of the release arches would skip the client's install altogether.
[ "$installed" -gt 0 ] || fail "no app ref was installed: this host runs none of the release arches (it runs: $(printf '%s ' $supported))"
# Flatpak does not refuse an unsigned appstream commit when it updates the appstream data (tried), so every listed head, the
# appstream ones too, is also pulled the way ostree does with signature checks on (commits and summary).
ostree --repo="$tmp/chk" init --mode=archive
ostree --repo="$tmp/chk" remote add --set=gpg-verify=true --set=gpg-verify-summary=true --gpg-import="$tmp/public.gpg" chk "file://$new"
# shellcheck disable=SC2046 # refs have no spaces (read_signlist)
ostree --repo="$tmp/chk" pull --untrusted chk $(cat "$tmp/sign.refs") > "$tmp/pull.log" 2>&1 || { sed 's/^/    /' "$tmp/pull.log" >&2; fail "a pull with signature checks of the listed refs failed"; }
echo "$me: a client with only the public key accepts the summary and the new commits"

# ---- the site, without git metadata and scratch files, and the bundle made from it ----
rm -rf "$old"
mv "$new" "$old"
# The tools that read the repository get an empty tmp/ to open it.
rm -rf "$old/tmp"
mkdir "$old/tmp"
# The bundle carries the public key (--gpg-keys) and the Flathub runtime repository, so that installing it without Flathub
# configured offers to add Flathub (inferred). It is made in scratch space until the repository has been checked again below.
mkdir "$tmp/bundle-out"
(cd "$old" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum > "$tmp/files.pre-bundle")
for arch in $release_arches; do
    flatpak build-bundle --arch="$arch" --gpg-keys="$tmp/public.gpg" --runtime-repo=https://dl.flathub.org/repo/flathub.flatpakrepo "$old" "$tmp/bundle-out/KuickShare-$arch.flatpak" "$app_id" "$branch" \
        > "$tmp/bundle.log" 2>&1 || { sed 's/^/    /' "$tmp/bundle.log" >&2; fail "flatpak build-bundle failed for $arch"; }
done
rm -rf "$old/tmp"
no_deltas "$old"
check_repo_entries "$old"
check_repo_paths "$old"
(cd "$old" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum > "$tmp/files.post-bundle")
# Building the bundles only reads the repository: no file may differ.
cmp -s "$tmp/files.pre-bundle" "$tmp/files.post-bundle" || fail "flatpak build-bundle changed the repository"
bundles=
: > "$tmp/flatpak.sums"
for arch in $release_arches; do
    mv "$tmp/bundle-out/KuickShare-$arch.flatpak" "$out/KuickShare-$arch.flatpak"
    flatpak_sha=$(sha256sum "$out/KuickShare-$arch.flatpak" | cut -d' ' -f1)
    bundles="${bundles:+$bundles, }KuickShare-$arch.flatpak $flatpak_sha"
    echo "flatpak_sha256_$arch=$flatpak_sha" >> "$tmp/flatpak.sums"
done
# Only the site of a release goes to gh-pages: a candidate is published as its bundles alone.
site_sha=
if [ "$branch" = stable ]; then
    tar --sort=name --owner=0 --group=0 --numeric-owner --exclude=./.git -C "$site" -cf "$out/site.tar" .
    site_sha=$(sha256sum "$out/site.tar" | cut -d' ' -f1)
    echo "$me: site.tar $site_sha, built on gh-pages $EXPECT_BASE_SHA; $bundles"
else
    echo "$me: $bundles, for the branch $branch (no site archive)"
fi
if [ -n "${GITHUB_OUTPUT:-}" ]; then
    {
        if [ -n "$site_sha" ]; then echo "site_sha256=$site_sha"; fi
        cat "$tmp/flatpak.sums"
        echo "base_sha=$EXPECT_BASE_SHA"
    } >> "$GITHUB_OUTPUT"
fi
