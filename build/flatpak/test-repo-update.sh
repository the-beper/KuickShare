#!/bin/sh
# Proves, with throw-away keys and a local web server, that the split signing of the release (build/release/prepare-,
# sign- and finish-flatpak-repo.sh) does not stop installed Flatpak clients from updating. Nothing real is used: no published
# repository, no real key, no network.
#
#   1. Site S1 is made the way releases were once made: the commits of the app and of its Debug extension (the legacy head
#      that gh-pages keeps) are signed when they are created, then
#      build/flatpak/publish-repo.sh finishes the repository. A client adds it from its .flatpakrepo and installs.
#   2. Site S2 is made the new way: an unsigned commit is exported on top of a clone of S1 (the build job), taken out with
#      build/release/export-flatpak-commits.sh, finished unsigned by prepare-flatpak-repo.sh, signed with the same key by
#      sign-flatpak-repo.sh (--check, --unpack, --sign), and checked and archived by finish-flatpak-repo.sh, which also builds the
#      bundle of the release; check-flatpak-bundle.sh installs that bundle with the real flatpak and checks its commit and signature.
#   3. The same URL then serves S3: S2 whose new commit (and summary) is signed by another key; the client's update must fail
#      and leave the installed commit alone. Then S2 itself: the update must succeed and reach the new commit, whose parent is
#      the installed one. There are no static deltas: the client fetches objects.
#      (A summary signed by another key alone is not refused by Flatpak 1.14 when the commits carry a trusted signature, so that
#      case is not asserted: the commit signature is what protects an installed client.)
#      S1 holds the x86_64 app and its Debug extension only, as gh-pages does; S2 adds the aarch64 app as a new ref, through the real
#      scripts, on this x86_64 host (which cannot run it: finish-flatpak-repo.sh installs only the refs of the arches the host runs).
#   4. Last, the release candidate path (KUICKSHARE_FLATPAK_BRANCH=beta): a repository of its own with the app ref beta of both arches alone
#      goes through the same scripts, and the x86_64 bundle installs beside the stable app (which stays at its commit); `flatpak make-current`
#      switches back.
# The application is the one the builds made: pass the repository of each arch (dist/flatpak-repo of the build-flatpak.sh run of that arch).
# The aarch64 bundle, its refs.txt and pins, the signed site of S2 and the public key are left in the output directory for a run on an
# aarch64 host (--client), which checks the bundle there and installs the aarch64 ref from that site, served locally.
# Runs where flatpak, ostree, gpg, git, python3 and curl are installed; CI runs it on plain ubuntu-24.04 with the apt packages the release's
# signing job installs, plus librsvg2-common (the re-export below validates an SVG icon), and --client on ubuntu-24.04-arm. Needs no
# D-Bus and no bwrap (verified in a container without user namespaces, where bwrap cannot start).
# Usage: build/flatpak/test-repo-update.sh <x86_64 built repository> <aarch64 built repository> <output directory>
#        build/flatpak/test-repo-update.sh --client <output directory of the first form>
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
id=io.github.the_beper.KuickShare
ref=app/$id/x86_64/stable
aref=app/$id/aarch64/stable
debug_ref=runtime/$id.Debug/x86_64/stable
arches="x86_64 aarch64"
fail() { echo "FAIL: $*" >&2; exit 1; }
built_of() { case $1 in x86_64) printf '%s\n' "$built_x86_64" ;; *) printf '%s\n' "$built_aarch64" ;; esac; } # the repository of an arch
client=
if [ "${1:-}" = --client ]; then
    [ $# -eq 2 ] || fail "usage: test-repo-update.sh --client <output directory>"
    client=$(readlink -f "$2")
else
    [ $# -eq 3 ] || fail "usage: test-repo-update.sh <x86_64 built repository> <aarch64 built repository> <output directory>"
    built_x86_64=$(readlink -f "$1")
    built_aarch64=$(readlink -f "$2")
    mkdir -p "$3"
    out=$(readlink -f "$3")
    [ -z "$(ls -A "$out")" ] || fail "$out is not empty"
    for a in $arches; do
        built=$(built_of "$a")
        [ -d "$built/objects" ] || fail "$built is not an OSTree repository (build with build/flatpak/build-flatpak.sh first)"
        ostree --repo="$built" rev-parse "app/$id/$a/stable" > /dev/null || fail "$built has no app/$id/$a/stable"
    done
    ostree --repo="$built_x86_64" rev-parse "$debug_ref" > /dev/null || fail "$built_x86_64 has no $debug_ref"
fi
# set_var NAME VALUE: a variable of the environment of the release scripts, named by a variable
set_var() { eval "$1=\$2; export $1"; }
# set_pins DIR: the hashes the build legs report, of DIR/<arch>/refs.txt and flatpak-commits.tar of every arch
set_pins() {
    for sp_a in $arches; do
        sp_up=$(printf '%s' "$sp_a" | tr 'a-z' 'A-Z')
        set_var "EXPECT_COMMITS_SHA256_$sp_up" "$(sha256sum "$1/$sp_a/flatpak-commits.tar" | cut -d' ' -f1)"
        set_var "EXPECT_REFS_SHA256_$sp_up" "$(sha256sum "$1/$sp_a/refs.txt" | cut -d' ' -f1)"
    done
}
export_leg() { KUICKSHARE_FLATPAK_ARCH=$1 "$root/build/release/export-flatpak-commits.sh" "$2" "$3"; } # <arch> <clone of gh-pages> <output>

work=$(mktemp -d)
server=
cleanup() {
    set +e
    [ -z "$server" ] || kill "$server" 2> /dev/null
    for home in "$work"/key-*; do
        [ -d "$home" ] && gpgconf --homedir "$home" --kill gpg-agent 2> /dev/null
    done
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
HOME=$work/home
export HOME
export KUICKSHARE_FLATPAK_ARCH=x86_64
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
mkdir -p "$HOME"

# ---- on an aarch64 host: the bundle and the site that the x86_64 host made ----
if [ -n "$client" ]; then
    [ "$(flatpak --default-arch)" = aarch64 ] || fail "--client runs on an aarch64 host, this one is $(flatpak --default-arch)"
    for f in KuickShare-aarch64.flatpak refs.txt site.tar signing-key.asc pins; do [ -f "$client/$f" ] || fail "$client/$f is missing"; done
    pin() { sed -n "s/^$1=//p" "$client/pins"; }
    # check-flatpak-bundle.sh looks at HEAD of a checkout: a one-commit repository stands in for it.
    git init -q --initial-branch=main "$work/checkout"
    git -C "$work/checkout" commit -q --allow-empty -m "Release"
    GITHUB_SHA=$(git -C "$work/checkout" rev-parse HEAD) KUICKSHARE_ROOT=$work/checkout RUNNER_TEMP=$work SIGNING_PUBKEY=$client/signing-key.asc \
        KUICKSHARE_FLATPAK_ARCH=aarch64 EXPECT_SHA256_FLATPAK=$(pin EXPECT_SHA256_FLATPAK) EXPECT_REFS_SHA256=$(pin EXPECT_REFS_SHA256) \
        "$root/build/release/check-flatpak-bundle.sh" "$client/KuickShare-aarch64.flatpak" "$client/refs.txt"
    echo "ok: the aarch64 bundle installs natively, at the listed commit, signed by the key"

    url=$(pin SITE_URL)
    port=${url#http://127.0.0.1:}
    port=${port%%/*}
    mkdir -p "$work/www/current"
    tar -xf "$client/site.tar" -C "$work/www/current"
    python3 -m http.server "$port" --bind 127.0.0.1 --directory "$work/www" > "$work/http.log" 2>&1 &
    server=$!
    for _ in $(seq 20); do curl -fsS -o /dev/null "$url/kuickshare.flatpakrepo" 2> /dev/null && break; sleep 0.5; done
    curl -fsS -o /dev/null "$url/kuickshare.flatpakrepo" || fail "the test server does not answer on $url (the port of the x86_64 run is taken?)"
    FLATPAK_USER_DIR=$work/client
    export FLATPAK_USER_DIR
    flatpak remote-add --user kuickshare "$url/kuickshare.flatpakrepo"
    flatpak install --user --noninteractive -y --no-deps --no-related kuickshare "$aref"
    listed=$(awk -F'\t' -v r="$aref" '$1 == r { print $2 }' "$client/refs.txt")
    installed=$(flatpak info --user --show-commit "$id")
    [ "$installed" = "$listed" ] || fail "the installed commit is $installed, not the listed $listed"
    # The installed commit must carry a signature of the test key: pulled into a repository whose only remote knows that key only.
    gpg --batch --dearmor < "$client/signing-key.asc" > "$work/public.gpg"
    ostree --repo="$work/chk" init --mode=archive
    ostree --repo="$work/chk" remote add --set=gpg-verify=true --gpg-import="$work/public.gpg" pinned "file://$work/nowhere"
    ostree --repo="$work/chk" pull-local --remote=pinned --gpg-verify "$FLATPAK_USER_DIR/repo" "$installed" \
        || fail "the installed commit $installed is not signed by the test key"
    echo "ok: an aarch64 client installed $installed from the signed site, as listed, signed by the test key"
    echo "done"
    exit 0
fi

# ---- two keys: the repository's (A) and somebody else's (B) ----
for k in a b; do
    mkdir -m 700 "$work/key-$k"
    GNUPGHOME=$work/key-$k gpg --batch --quiet --pinentry-mode loopback --passphrase '' --quick-gen-key "KuickShare test $k" ed25519 sign never
    GNUPGHOME=$work/key-$k gpg --batch --list-keys --with-colons | awk -F: '$1 == "fpr" { print $10; exit }' > "$work/key-$k/fpr"
    GNUPGHOME=$work/key-$k gpg --batch --armor --export "$(cat "$work/key-$k/fpr")" > "$work/key-$k/public.asc"
done
fpr_a=$(cat "$work/key-a/fpr")

port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
url=http://127.0.0.1:$port/current
mkdir "$work/www"

# ---- S1: signed when the commit is made (the old way) ----
s1=$work/s1
# ostree on Ubuntu does not create missing parent directories of a new repository.
mkdir "$s1"
ostree --repo="$s1/repo" init --mode=archive-z2
flatpak build-commit-from --src-repo="$built_x86_64" --src-ref="$ref" --gpg-sign="$fpr_a" --gpg-homedir="$work/key-a" \
    --no-update-summary --subject="update test 1" "$s1/repo" "$ref"
# The Debug extension of earlier releases: its head stays on gh-pages, signed and unchanged, while the release no longer exports it.
flatpak build-commit-from --src-repo="$built_x86_64" --src-ref="$debug_ref" --gpg-sign="$fpr_a" --gpg-homedir="$work/key-a" \
    --no-update-summary --subject="update test 1 (Debug)" "$s1/repo" "$debug_ref"
GNUPGHOME=$work/key-a GPG_KEY_ID=$fpr_a "$root/build/flatpak/publish-repo.sh" "$s1" "$url"
c1=$(ostree --repo="$s1/repo" rev-parse "$ref")
echo "ok: S1 built the old way, commit $c1"

# ---- gh-pages as a git remote, a clone for the build job to export onto ----
git init -q --bare --initial-branch=gh-pages "$work/origin.git"
git -C "$s1" init -q --initial-branch=gh-pages
git -C "$s1" add --all
git -C "$s1" commit -q -m "S1"
git -C "$s1" push -q "$work/origin.git" gh-pages
# One build leg per arch, each on its own clone of gh-pages (which has the x86_64 ref only).
for a in $arches; do
    git clone -q --depth 1 --branch gh-pages "file://$work/origin.git" "$work/pages-$a"
    # As in the release: a clone lacks the empty directories of the repository.
    mkdir -p "$work/pages-$a/repo/refs/heads" "$work/pages-$a/repo/refs/mirrors" "$work/pages-$a/repo/refs/remotes" "$work/pages-$a/repo/tmp"
done

# ---- S2: the build jobs export an unsigned commit with another tree, the sign job signs it ----
for a in $arches; do
    built=$(built_of "$a")
    ostree --repo="$built" checkout --user-mode "app/$id/$a/stable" "$work/tree-$a"
    chmod -R u+w "$work/tree-$a"
    mkdir -p "$work/tree-$a/files/share/kuickshare"
    echo "repository update test" > "$work/tree-$a/files/share/kuickshare/update-test"
    # Every release changes the appstream data (a new <release>), so build-update-repo makes new, unsigned appstream commits that
    # the sign list must carry. Done when the built tree has appstream data.
    for xml in "$work/tree-$a"/files/share/app-info/xmls/*.xml.gz; do
        [ -f "$xml" ] || continue
        gzip -dc "$xml" | sed 's|<summary>[^<]*</summary>|<summary>update test 2</summary>|' | gzip -n > "$xml.new"
        mv "$xml.new" "$xml"
    done
    # No sandbox for the icon check: it needs user namespaces, which CI runners may restrict. The arch is given: build-export does not run the app.
    flatpak build-export --disable-sandbox --arch="$a" "$work/changed-$a" "$work/tree-$a" stable
    flatpak build-commit-from --src-repo="$work/changed-$a" --src-ref="app/$id/$a/stable" --no-update-summary --subject="update test 2" "$work/pages-$a/repo" "app/$id/$a/stable"
    export_leg "$a" "$work/pages-$a" "$work/commits/$a"
done
# The checks of the scripts look at HEAD of a checkout: a one-commit repository stands in for it.
git init -q --initial-branch=main "$work/checkout"
git -C "$work/checkout" commit -q --allow-empty -m "Release"
sha=$(git -C "$work/checkout" rev-parse HEAD)
export GITHUB_SHA="$sha" KUICKSHARE_ROOT="$work/checkout" PAGES_REMOTE="file://$work/origin.git" SITE_URL="$url" RUNNER_TEMP="$work" SIGNING_PUBKEY="$work/key-a/public.asc"
# prepare lists the published releases with gh (no network, no real repository here): one, at the version of the app that S1
# publishes, with the Flatpak bundle. prepare reads that version from the signed app head with the real ostree and compares it.
version=$(ostree --repo="$built_x86_64" cat "$ref" "/files/share/metainfo/$id.metainfo.xml" | awk '/<release / && !d { v = $0; sub(/.*version="/, "", v); sub(/".*/, "", v); print v; d = 1 }') || true
[ -n "$version" ] || fail "the built app has no metainfo with a release (/files/share/metainfo/$id.metainfo.xml)"
mkdir "$work/bin"
printf '#!/bin/sh\necho '"'"'[{"tag_name":"v%s","draft":false,"prerelease":false,"assets":[{"name":"KuickShare-x86_64.flatpak","state":"uploaded"}]}]'"'"'\n' "$version" > "$work/bin/gh"
chmod +x "$work/bin/gh"
export GITHUB_REPOSITORY=example/KuickShare PATH="$work/bin:$PATH"
base=$(git -C "$work/origin.git" rev-parse gh-pages)
mkdir "$work/ci"
set_pins "$work/commits"
# prepare-flatpak: no key
GITHUB_OUTPUT=$work/ci/prepare.out "$root/build/release/prepare-flatpak-repo.sh" "$work/commits" "$work/prepared"
EXPECT_PREPARED_SHA256=$(sed -n 's/^prepared_sha256=//p' "$work/ci/prepare.out")
EXPECT_SIGNLIST_SHA256=$(sed -n 's/^signlist_sha256=//p' "$work/ci/prepare.out")
# check-flatpak: the checks, without the key, on a machine of their own
EXPECT_PREPARED_SHA256=$EXPECT_PREPARED_SHA256 EXPECT_SIGNLIST_SHA256=$EXPECT_SIGNLIST_SHA256 EXPECT_BASE_SHA=$base \
    GITHUB_OUTPUT=$work/ci/check.out EXPECT_HEADS_SHA256=$(sed -n 's/^heads_sha256=//p' "$work/ci/prepare.out") \
    "$root/build/release/sign-flatpak-repo.sh" --check "$work/prepared/prepared.tar" "$work/prepared/sign-list.txt" "$work/commits" "$work/checked"
# sign-flatpak: the checked files against the hashes of the check, prepare and build, without the key, then the key in the step that signs
EXPECT_CHECKED_SHA256=$(sed -n 's/^checked_sha256=//p' "$work/ci/check.out") EXPECT_SIGNLIST_SHA256=$EXPECT_SIGNLIST_SHA256 \
    EXPECT_HEADS_SHA256=$(sed -n 's/^heads_sha256=//p' "$work/ci/prepare.out") \
    "$root/build/release/sign-flatpak-repo.sh" --unpack "$work/checked/checked-repo.tar" "$work/checked/sign-list.txt" "$work/commits" "$work/signwork"
FLATPAK_GPG_PRIVATE_KEY=$(GNUPGHOME=$work/key-a gpg --batch --pinentry-mode loopback --passphrase '' --armor --export-secret-keys "$fpr_a") \
    GITHUB_OUTPUT=$work/ci/sign.out "$root/build/release/sign-flatpak-repo.sh" --sign "$work/signwork" "$work/signed-repo"
# finish-flatpak: no key
EXPECT_PREPARED_SHA256=$EXPECT_PREPARED_SHA256 EXPECT_SIGNLIST_SHA256=$EXPECT_SIGNLIST_SHA256 EXPECT_BASE_SHA=$base \
    EXPECT_SIGNED_SHA256=$(sed -n 's/^signed_sha256=//p' "$work/ci/sign.out") \
    "$root/build/release/finish-flatpak-repo.sh" "$work/prepared/prepared.tar" "$work/prepared/sign-list.txt" "$work/signed-repo/signed-repo.tar" "$work/commits" "$work/signed" \
    > "$work/finish.log" 2>&1 || { cat "$work/finish.log"; fail "finish-flatpak-repo.sh failed"; }
cat "$work/finish.log"
# This host runs x86_64 only: the aarch64 ref is not installed here, and its signatures are checked by the pull of finish.
grep -q "app/$id/aarch64/stable is not installed here: this host does not run aarch64" "$work/finish.log" || fail "finish did not skip the install of the aarch64 ref"
[ -f "$work/signed/KuickShare-aarch64.flatpak" ] || fail "finish built no aarch64 bundle"
# check-bundle: installs the bundle finish built (build/release/check-flatpak-bundle.sh) with the real flatpak and ostree
EXPECT_SHA256_FLATPAK=$(sha256sum "$work/signed/KuickShare-x86_64.flatpak" | cut -d' ' -f1) EXPECT_REFS_SHA256=$(sha256sum "$work/commits/x86_64/refs.txt" | cut -d' ' -f1) \
    "$root/build/release/check-flatpak-bundle.sh" "$work/signed/KuickShare-x86_64.flatpak" "$work/commits/x86_64/refs.txt"
mkdir "$work/s2"
tar -xf "$work/signed/site.tar" -C "$work/s2"
c2=$(ostree --repo="$work/s2/repo" rev-parse "$ref")
a2=$(ostree --repo="$work/s2/repo" rev-parse "$aref")
[ "$(awk -F'\t' -v r="$aref" '$1 == r { print $2 }' "$work/commits/aarch64/refs.txt")" = "$a2" ] || fail "the aarch64 commit of the site is not the one the build listed"
[ -z "$(ostree --repo="$work/s2/repo" rev-parse "$a2^" 2> /dev/null)" ] || fail "the aarch64 ref is new and has a parent"
# The appstream data of each arch, which a software center on that arch reads: written by build-update-repo for the arches it finds.
for appstream in appstream/aarch64 appstream2/aarch64 appstream/x86_64 appstream2/x86_64; do
    ostree --repo="$work/s2/repo" refs | grep -qxF "$appstream" || fail "the site has no $appstream"
done
# What the aarch64 host takes over: the bundle, its refs.txt and pins, the signed site and the public key.
cp "$work/signed/KuickShare-aarch64.flatpak" "$out/"
cp "$work/commits/aarch64/refs.txt" "$out/refs.txt"
cp "$work/signed/site.tar" "$out/site.tar"
cp "$work/key-a/public.asc" "$out/signing-key.asc"
printf 'EXPECT_SHA256_FLATPAK=%s\nEXPECT_REFS_SHA256=%s\nSITE_URL=%s\n' "$(sha256sum "$out/KuickShare-aarch64.flatpak" | cut -d' ' -f1)" \
    "$(sha256sum "$out/refs.txt" | cut -d' ' -f1)" "$url" > "$out/pins"
[ "$c2" != "$c1" ] || fail "the new commit is the old one"
[ "$(ostree --repo="$work/s2/repo" rev-parse "$c2^")" = "$c1" ] || fail "the new commit does not have the old one as its parent"
echo "ok: S2 built the new way, commit $c2 on top of $c1"

# ---- S4: gh-pages as an attacker could write it: refs/heads/X moved to another commit, the signed summary left as it was ----
# ostree takes the commit of a ref from the verified summary (tried), so a pull alone would not notice; prepare compares the refs.
fpr_b=$(cat "$work/key-b/fpr")
mkdir -p "$work/evil-tree/files"
echo evil > "$work/evil-tree/files/evil"
for variant in unsigned other-key; do
    git clone -q --bare "file://$work/origin.git" "$work/origin-$variant.git"
    git clone -q --depth 1 --branch gh-pages "file://$work/origin-$variant.git" "$work/bad-$variant"
    mkdir -p "$work/bad-$variant/repo/refs/heads" "$work/bad-$variant/repo/refs/mirrors" "$work/bad-$variant/repo/refs/remotes" "$work/bad-$variant/repo/tmp"
    if [ "$variant" = unsigned ]; then signing=; else signing="--gpg-sign=$fpr_b --gpg-homedir=$work/key-b"; fi
    # shellcheck disable=SC2086 # the options have no spaces
    ostree --repo="$work/bad-$variant/repo" commit --branch="$ref" --tree=dir="$work/evil-tree" --no-xattrs --subject="moved ref ($variant)" $signing > /dev/null
    git -C "$work/bad-$variant" add --all
    git -C "$work/bad-$variant" commit -q -m "ref moved, summary unchanged"
    git -C "$work/bad-$variant" push -q "file://$work/origin-$variant.git" HEAD:gh-pages
    # the build job exports on top of that gh-pages, as it would
    git clone -q --depth 1 --branch gh-pages "file://$work/origin-$variant.git" "$work/pages-$variant"
    mkdir -p "$work/pages-$variant/repo/refs/heads" "$work/pages-$variant/repo/refs/mirrors" "$work/pages-$variant/repo/refs/remotes" "$work/pages-$variant/repo/tmp"
    # both legs build on that gh-pages, as they would
    for a in $arches; do
        if [ "$a" = x86_64 ]; then leg=$work/pages-$variant; else leg=$work/pages-$variant-$a; git clone -q --depth 1 --branch gh-pages "file://$work/origin-$variant.git" "$leg"; fi
        mkdir -p "$leg/repo/refs/heads" "$leg/repo/refs/mirrors" "$leg/repo/refs/remotes" "$leg/repo/tmp"
        flatpak build-commit-from --src-repo="$work/changed-$a" --src-ref="app/$id/$a/stable" --no-update-summary --subject="update test 3" "$leg/repo" "app/$id/$a/stable"
        export_leg "$a" "$leg" "$work/commits-$variant/$a" > /dev/null
    done
    if (
        set_pins "$work/commits-$variant"
        PAGES_REMOTE=file://$work/origin-$variant.git "$root/build/release/prepare-flatpak-repo.sh" "$work/commits-$variant" "$work/prepared-$variant"
    ) > "$work/prepare-$variant.log" 2>&1; then
        cat "$work/prepare-$variant.log"
        fail "prepare accepted a gh-pages whose ref was moved under the signed summary ($variant)"
    fi
    grep -q "not the refs and commits of its signed summary" "$work/prepare-$variant.log" || { cat "$work/prepare-$variant.log"; fail "prepare refused ($variant) for another reason"; }
    [ ! -e "$work/prepared-$variant/prepared.tar" ] || fail "prepare wrote its output after refusing ($variant)"
done
echo "ok: a gh-pages with a ref moved under its signed summary is refused (commit unsigned, or signed by another key)"

# ---- S3: S2 whose new commit is signed by somebody else (the published key's signature removed) ----
cp -a "$work/s2" "$work/s3"
fpr_b=$(cat "$work/key-b/fpr")
ostree --repo="$work/s3/repo" gpg-sign --delete --gpg-homedir="$work/key-a" "$c2" "$fpr_a" > /dev/null
ostree --repo="$work/s3/repo" gpg-sign --gpg-homedir="$work/key-b" "$c2" "$fpr_b"
flatpak build-update-repo --gpg-sign="$fpr_b" --gpg-homedir="$work/key-b" "$work/s3/repo" > /dev/null

# ---- the server and the client ----
python3 -m http.server "$port" --bind 127.0.0.1 --directory "$work/www" > "$work/http.log" 2>&1 &
server=$!
serve() { ln -sfn "$1" "$work/www/current"; }
serve "$work/s1"
for _ in $(seq 20); do curl -fsS -o /dev/null "$url/kuickshare.flatpakrepo" 2> /dev/null && break; sleep 0.5; done
curl -fsS -o /dev/null "$url/kuickshare.flatpakrepo" || fail "the test server does not answer"

FLATPAK_USER_DIR=$work/client
export FLATPAK_USER_DIR
flatpak remote-add --user kuickshare "$url/kuickshare.flatpakrepo"
flatpak install --user --noninteractive -y --no-deps --no-related kuickshare "$ref"
installed() { flatpak info --user --show-commit "$id"; }
[ "$(installed)" = "$c1" ] || fail "the installed commit is $(installed), not $c1"
echo "ok: a client installed S1 from its .flatpakrepo"

update() { flatpak update --user --noninteractive -y --no-deps --no-related "$id"; }

serve "$work/s3"
update > "$work/update-s3.log" 2>&1 || true
[ "$(installed)" = "$c1" ] || { cat "$work/update-s3.log"; fail "a commit signed by another key was installed"; }
echo "ok: a commit signed by another key is refused"

serve "$work/s2"
before=$(wc -l < "$work/http.log")
update || fail "the update to the repository signed the new way failed"
[ "$(installed)" = "$c2" ] || fail "the installed commit is $(installed), not $c2"
if tail -n +"$((before + 1))" "$work/http.log" | grep -q '/repo/deltas/'; then fail "the client asked for a static delta, and the site has none"; fi
echo "ok: the client updated from $c1 to $c2 (child of $c1), without static deltas"
# The one signed summary lists the aarch64 ref too (a client reads only the sub-summary of the arch it asks for).
flatpak remote-ls --user --arch=aarch64 --app --columns=ref kuickshare | grep -qF "$id/aarch64/stable" || fail "the site does not list the aarch64 ref"
echo "ok: the site lists the aarch64 ref"

# ---- a release candidate: the beta bundle installs beside the stable app, and make-current switches back ----
# The candidate path of the release scripts (KUICKSHARE_FLATPAK_BRANCH=beta): a repository of its own made on an empty folder, the app
# refs beta of both arches alone, no appstream data, no gh-pages. The bundle goes into the client that has the stable app from the remote.
for a in $arches; do
    flatpak build-export --disable-sandbox --arch="$a" "$work/changed-beta-$a" "$work/tree-$a" beta
    mkdir -p "$work/beta-pages-$a"
    ostree --repo="$work/beta-pages-$a/repo" init --mode=archive-z2
    ostree --repo="$work/beta-pages-$a/repo" pull-local "$work/changed-beta-$a" "app/$id/$a/beta"
done
(
    export KUICKSHARE_FLATPAK_BRANCH=beta
    for a in $arches; do export_leg "$a" "$work/beta-pages-$a" "$work/beta-commits/$a"; done
    set_pins "$work/beta-commits"
    beta_refs=$EXPECT_REFS_SHA256_X86_64
    GITHUB_OUTPUT=$work/ci/beta-prepare.out "$root/build/release/prepare-flatpak-repo.sh" "$work/beta-commits" "$work/beta-prepared"
    EXPECT_PREPARED_SHA256=$(sed -n 's/^prepared_sha256=//p' "$work/ci/beta-prepare.out") EXPECT_SIGNLIST_SHA256=$(sed -n 's/^signlist_sha256=//p' "$work/ci/beta-prepare.out") \
        EXPECT_BASE_SHA=- GITHUB_OUTPUT=$work/ci/beta-check.out EXPECT_HEADS_SHA256=$(sed -n 's/^heads_sha256=//p' "$work/ci/beta-prepare.out") \
        "$root/build/release/sign-flatpak-repo.sh" --check "$work/beta-prepared/prepared.tar" "$work/beta-prepared/sign-list.txt" "$work/beta-commits" "$work/beta-checked"
    EXPECT_CHECKED_SHA256=$(sed -n 's/^checked_sha256=//p' "$work/ci/beta-check.out") EXPECT_SIGNLIST_SHA256=$(sed -n 's/^signlist_sha256=//p' "$work/ci/beta-prepare.out") \
        EXPECT_HEADS_SHA256=$(sed -n 's/^heads_sha256=//p' "$work/ci/beta-prepare.out") \
        "$root/build/release/sign-flatpak-repo.sh" --unpack "$work/beta-checked/checked-repo.tar" "$work/beta-checked/sign-list.txt" "$work/beta-commits" "$work/beta-signwork"
    FLATPAK_GPG_PRIVATE_KEY=$(GNUPGHOME=$work/key-a gpg --batch --pinentry-mode loopback --passphrase '' --armor --export-secret-keys "$fpr_a") \
        GITHUB_OUTPUT=$work/ci/beta-sign.out "$root/build/release/sign-flatpak-repo.sh" --sign "$work/beta-signwork" "$work/beta-signed-repo"
    EXPECT_PREPARED_SHA256=$(sed -n 's/^prepared_sha256=//p' "$work/ci/beta-prepare.out") EXPECT_SIGNLIST_SHA256=$(sed -n 's/^signlist_sha256=//p' "$work/ci/beta-prepare.out") \
        EXPECT_BASE_SHA=- EXPECT_SIGNED_SHA256=$(sed -n 's/^signed_sha256=//p' "$work/ci/beta-sign.out") \
        "$root/build/release/finish-flatpak-repo.sh" "$work/beta-prepared/prepared.tar" "$work/beta-prepared/sign-list.txt" "$work/beta-signed-repo/signed-repo.tar" "$work/beta-commits" "$work/beta-signed"
    EXPECT_SHA256_FLATPAK=$(sha256sum "$work/beta-signed/KuickShare-x86_64.flatpak" | cut -d' ' -f1) EXPECT_REFS_SHA256=$beta_refs \
        "$root/build/release/check-flatpak-bundle.sh" "$work/beta-signed/KuickShare-x86_64.flatpak" "$work/beta-commits/x86_64/refs.txt"
)
[ ! -e "$work/beta-signed/site.tar" ] || fail "a candidate has a site archive"
flatpak install --user --noninteractive -y --no-deps --no-related --bundle "$work/beta-signed/KuickShare-x86_64.flatpak"
[ -n "$(flatpak info --user --show-commit "$id" beta)" ] || fail "the beta bundle did not install"
[ "$(readlink "$FLATPAK_USER_DIR/app/$id/current")" = x86_64/beta ] || fail "current is $(readlink "$FLATPAK_USER_DIR/app/$id/current") after the beta install, not x86_64/beta"
[ "$(flatpak info --user --show-commit "$id" stable)" = "$c2" ] || fail "the stable app is not at $c2 after installing the beta bundle (it should install beside it)"
echo "ok: the beta bundle installed beside the stable app, which is still at $c2"
flatpak make-current --user "$id" stable
[ "$(readlink "$FLATPAK_USER_DIR/app/$id/current")" = x86_64/stable ] || fail "make-current did not make the stable branch the current one"
echo "ok: flatpak make-current --user $id stable switched back to the stable app"
echo "done"
