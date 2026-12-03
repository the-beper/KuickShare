#!/bin/sh
# Local simulation of the release: runs the real check-version.sh, verify-assets.sh, export-flatpak-commits.sh,
# prepare-flatpak-repo.sh, sign-flatpak-repo.sh, finish-flatpak-repo.sh, check-flatpak-bundle.sh, publish.sh and post-publish.sh
# (and build/flatpak/publish-repo.sh) against fixtures, with gh, flatpak, ostree and
# curl replaced by the fakes in build/release/testdata (put first in PATH). The signatures are real GnuPG signatures made
# with ephemeral keys generated in temporary keyrings; no real key, no network, no container.
# Needs only sh, git, gpg 2.2+, python3, tar, sha256sum, sha1sum, truncate. Everything happens in a mktemp directory that is removed
# at the end; the object size guard case copies files of 100 MiB and more, so that directory needs about 250 MiB (the peak of a
# whole run, measured with du). Output is TAP: "ok N - ..." lines and "# <passed>/<total> passed"; the exit status is not 0 if a case fails.
#
# What it does NOT show (see CONTRIBUTING.md, Releases): that real flatpak, ostree, gh and GitHub Pages behave like the
# fakes. build/flatpak/test-repo-update.sh covers the real Flatpak client; the rest needs a release.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$here/../.." && pwd)
td=$here/testdata

for tool in git gpg python3 tar sha256sum sha1sum base64 truncate; do
    command -v "$tool" > /dev/null || { echo "Bail out! $tool is needed"; exit 2; }
done

work=$(mktemp -d)
keys=$work/keys
mkdir -p "$keys" "$work/bin" "$work/home"
cleanup() {
    set +e
    for home in "$keys"/*; do
        [ -d "$home" ] && gpgconf --homedir "$home" --kill gpg-agent 2> /dev/null
    done
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# The fakes, first in PATH; git and gpg stay the real ones. No configuration of the host leaks in.
for fake in gh flatpak ostree curl; do ln -s "$td/fake-$fake" "$work/bin/$fake"; done
PATH=$work/bin:$PATH
HOME=$work/home
GNUPGHOME=$work/gnupg-unused
GIT_CONFIG_GLOBAL=/dev/null
GIT_CONFIG_SYSTEM=/dev/null
GIT_AUTHOR_NAME=simulate GIT_AUTHOR_EMAIL=simulate@example.invalid
GIT_COMMITTER_NAME=simulate GIT_COMMITTER_EMAIL=simulate@example.invalid
export PATH HOME GNUPGHOME GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
mkdir -m 700 "$GNUPGHOME"

rel=$repo_root/build/release
app_id=io.github.the_beper.KuickShare
# The arches of release_arches in flatpak-lib.sh (test_release_workflow.py checks that the workflow lists the same): every release of the
# simulation has a leg of each. gh-pages is x86_64 only, as the real one, so the aarch64 ref is new in the first release.
arches="x86_64 aarch64"
total=81
n=0
passed=0
failed=0
case_failed=0
diag=
rc=0
zero64=$(printf '%064d' 0)

# ---- test harness ----
run() { # run a command, keep its output in $work/last.out and in the log of everything, its status in $rc
    rc=0
    "$@" > "$work/last.out" 2>&1 || rc=$?
    cat "$work/last.out" >> "$work/all.log"
}
check() { # check "what" command args...: records a failure when the command fails
    what=$1
    shift
    if "$@"; then :; else
        case_failed=1
        diag="$diag# FAILED: $what
"
    fi
}
end_case() {
    n=$((n + 1))
    if [ "$case_failed" = 0 ]; then
        passed=$((passed + 1))
        echo "ok $n - $1"
    else
        failed=$((failed + 1))
        echo "not ok $n - $1"
        printf '%s' "$diag"
        echo "# last output:"
        sed 's/^/#   /' "$work/last.out" | tail -n 12
    fi
    case_failed=0
    diag=
}
up() { printf '%s' "$1" | tr 'a-z' 'A-Z'; }
set_var() { eval "$1=\$2; export $1"; } # set_var NAME VALUE: a variable of the environment of the jobs, named by a variable
not() { ! "$@"; }
rc_is() { [ "$rc" -eq "$1" ]; }
rc_fails() { [ "$rc" -ne 0 ]; }
out_has() { grep -q -e "$1" "$work/last.out"; }
file_has() { grep -q -e "$2" "$1"; }
same() { [ "$1" = "$2" ]; }
sha256_of() { sha256sum "$1" 2> /dev/null | cut -d' ' -f1; }
gh_count() { awk -v p="$1" '$0 == p { c++ } END { print c + 0 }' "$FAKE_GH_LOG"; }
gh_calls() { [ "$(wc -l < "$FAKE_GH_LOG")" -eq 0 ]; }
release_state() { # "none", or "draft|published|prerelease <number of assets> latest|-"
    python3 -I -c '
import json, sys
state = json.load(open(sys.argv[1]))
found = [r for r in state["releases"] if r["tag_name"] == sys.argv[2]]
if not found:
    print("none")
else:
    r = found[0]
    kind = "draft" if r["draft"] else "prerelease" if r.get("prerelease") else "published"
    print(kind, len(r["assets"]), "latest" if state["latest"] == r["id"] else "-")
' "$FAKE_GH_STATE" "$RELEASE_TAG"
}
state_is() { [ "$(release_state)" = "$1" ]; }
pages_head() { git -C "$origin" rev-parse --verify -q refs/heads/gh-pages; }
pages_file() { git -C "$origin" show "refs/heads/gh-pages:$1"; }
no_leftovers() { [ -z "$(find "$RUNNER_TEMP" -mindepth 1 -maxdepth 1)" ] && [ -z "$(find /dev/shm -maxdepth 1 -name 'kuickshare-gnupg.*' 2> /dev/null)" ]; }

# ---- ephemeral keys: a real GnuPG key pair each, made in a keyring that exists only in this run ----
gen_key() {
    d=$keys/$1
    mkdir -m 700 "$d"
    GNUPGHOME=$d gpg --batch --pinentry-mode loopback --passphrase '' --quick-gen-key "KuickShare ephemeral $1" ed25519 sign never > "$d/gen.log" 2>&1 \
        || { cat "$d/gen.log"; echo "Bail out! cannot generate a key"; exit 2; }
    GNUPGHOME=$d gpg --batch --list-keys --with-colons 2>> "$d/gen.log" | awk -F: '$1 == "fpr" { print $10; exit }' > "$d/fpr"
    GNUPGHOME=$d gpg --batch --pinentry-mode loopback --passphrase '' --armor --export-secret-keys "$(cat "$d/fpr")" 2>> "$d/gen.log" > "$d/secret.asc"
    GNUPGHOME=$d gpg --batch --armor --export "$(cat "$d/fpr")" 2>> "$d/gen.log" > "$d/pub.asc"
    GNUPGHOME=$d gpg --batch --list-secret-keys --with-keygrip --with-colons 2>> "$d/gen.log" | awk -F: '$1 == "grp" { print $10 }' > "$d/grips"
}
use_secret() { FLATPAK_GPG_PRIVATE_KEY=$(cat "$keys/$1/secret.asc"); export FLATPAK_GPG_PRIVATE_KEY; }
drop_secret() { unset FLATPAK_GPG_PRIVATE_KEY; }

# ---- fixtures ----
make_assets() { # <dir> <version> [<tarball inner version>]
    d=$1
    v=$2
    mkdir -p "$d" "$d.tarstage/KuickShare-$v-x86_64/usr/share/kuickshare"
    { printf '\177ELF'; echo "fake AppImage $v"; } > "$d/KuickShare-x86_64.AppImage"
    echo "${3:-$v}" > "$d.tarstage/KuickShare-$v-x86_64/usr/share/kuickshare/VERSION"
    echo '#!/bin/sh' > "$d.tarstage/KuickShare-$v-x86_64/install.sh"
    tar -C "$d.tarstage" -czf "$d/KuickShare-x86_64.tar.gz" "KuickShare-$v-x86_64"
    for a in $arches; do echo "fake flatpak bundle $v $a" > "$d/KuickShare-$a.flatpak"; done
    python3 -I - "$d" <<'PY'
import hashlib
import sys

d = sys.argv[1]
data = open(d + "/KuickShare-x86_64.AppImage", "rb").read()
header = ("zsync: 0.6.2\nFilename: KuickShare-x86_64.AppImage\nMTime: Thu, 01 Jan 2026 00:00:00 +0000\nBlocksize: 2048\n"
          "Length: %d\nHash-Lengths: 2,2,5\nURL: KuickShare-x86_64.AppImage\nSHA-1: %s\n\n" % (len(data), hashlib.sha1(data).hexdigest()))
open(d + "/KuickShare-x86_64.AppImage.zsync", "wb").write(header.encode() + b"\0fake block checksums")
PY
    rm -rf "$d.tarstage"
}

make_world() { # <number>: a fresh project, origin and published repository, and the environment the scripts read
    w=$work/w$1
    origin=$w/origin.git
    mkdir -p "$w/runner-temp"
    git init -q --bare --initial-branch=main "$origin"
    seed=$w/seed
    git init -q --initial-branch=main "$seed"
    mkdir -p "$seed/src/shell" "$seed/data"
    printf '[package]\nname = "kuickshare-core"\nversion = "1.2.3"\n\n[dependencies]\nfoo = "1"\n' > "$seed/Cargo.toml"
    printf 'cmake_minimum_required(VERSION 3.20)\nproject(kuickshare VERSION 1.2.3 LANGUAGES CXX)\n' > "$seed/src/shell/CMakeLists.txt"
    cat > "$seed/data/$app_id.metainfo.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<component type="desktop-application">
  <releases>
    <release version="1.2.3" date="2026-01-01">
      <description>
        <p>Fixes the simulation.</p>
        <ul>
          <li>First change with <code>code</code>.</li>
        </ul>
      </description>
      <url type="details">https://github.com/example/KuickShare/releases/tag/v1.2.3</url>
    </release>
    <release version="1.2.2" date="2025-12-01">
      <description>
        <p>Older.</p>
      </description>
    </release>
  </releases>
</component>
XML
    git -C "$seed" add -A
    git -C "$seed" commit -q -m "Release 1.2.3"
    git -C "$seed" tag -a v1.2.3 -m v1.2.3
    git -C "$seed" push -q "$origin" main v1.2.3
    git clone -q "$origin" "$w/checkout"

    RELEASE_TAG=v1.2.3
    GITHUB_SHA=$(git -C "$w/checkout" rev-parse HEAD)
    GITHUB_REPOSITORY=example/KuickShare
    KUICKSHARE_ROOT=$w/checkout
    SITE_URL=https://pages.example/KuickShare
    PAGES_REMOTE=file://$origin
    REPO_REMOTE=file://$origin
    RUNNER_TEMP=$w/runner-temp
    SIGNING_PUBKEY=$keys/a/pub.asc
    GH_TOKEN=ephemeral-test-token
    PAGES_WAIT_SECS=3
    PAGES_POLL_INTERVAL=1
    LIST_WAIT_SECS=2
    LIST_POLL_INTERVAL=1
    FAKE_GH_LIST_LAG=
    FAKE_GH_STATE=$w/gh-state.json
    FAKE_GH_LOG=$w/gh.log
    FAKE_GH_ORIGIN=$origin
    FAKE_GH_FAIL=
    FAKE_GH_PARTIAL=
    FAKE_GH_NO_DIGEST=
    FAKE_GH_ON_UPLOAD=
    ATTEST_BY_HAND=
    DOWNLOAD_BASE_URL=https://github.example/$GITHUB_REPOSITORY/releases/latest/download
    FAKE_DOWNLOAD_URL=$DOWNLOAD_BASE_URL
    FAKE_DOWNLOAD_TAG=
    FAKE_PAGES_ORIGIN=$origin
    FAKE_PAGES_URL=$SITE_URL
    FAKE_PAGES_STALE=
    FAKE_PAGES_ON_POLL=
    FAKE_FLATPAK_FAIL=
    FAKE_FLATPAK_TAMPER=
    FAKE_FLATPAK_VERSION=
    FAKE_FLATPAK_DEFAULT_ARCH=
    FAKE_FLATPAK_SUPPORTED_ARCHES=
    KUICKSHARE_FLATPAK_ARCH=x86_64
    FAKE_OSTREE_LOG=$w/ostree.log
    FAKE_OSTREE_ORPHAN=
    FAKE_FLATPAK_LOG=$w/flatpak.log
    export RELEASE_TAG GITHUB_SHA GITHUB_REPOSITORY KUICKSHARE_ROOT SITE_URL PAGES_REMOTE REPO_REMOTE RUNNER_TEMP SIGNING_PUBKEY GH_TOKEN
    export PAGES_WAIT_SECS PAGES_POLL_INTERVAL LIST_WAIT_SECS LIST_POLL_INTERVAL FAKE_GH_LIST_LAG FAKE_GH_STATE FAKE_GH_LOG FAKE_GH_ORIGIN FAKE_GH_FAIL FAKE_GH_PARTIAL FAKE_GH_NO_DIGEST
    export FAKE_PAGES_ORIGIN FAKE_PAGES_URL FAKE_PAGES_STALE FAKE_OSTREE_LOG FAKE_OSTREE_ORPHAN FAKE_FLATPAK_LOG
    export FAKE_GH_ON_UPLOAD DOWNLOAD_BASE_URL FAKE_DOWNLOAD_URL FAKE_DOWNLOAD_TAG FAKE_PAGES_ON_POLL FAKE_FLATPAK_FAIL FAKE_FLATPAK_TAMPER FAKE_FLATPAK_VERSION
    export FAKE_FLATPAK_DEFAULT_ARCH FAKE_FLATPAK_SUPPORTED_ARCHES KUICKSHARE_FLATPAK_ARCH
    unset FAKE_GH_ATTESTED FAKE_GH_ATTEST_COMMIT FAKE_GH_ATTEST_REF KUICKSHARE_FLATPAK_BRANCH
    : > "$FAKE_GH_LOG"
    echo '{"next_id": 1, "releases": [], "latest": null}' > "$FAKE_GH_STATE"
    unset EXPECT_SHA256_APPIMAGE EXPECT_SHA256_ZSYNC EXPECT_SHA256_TARBALL
    for a in $arches; do unset "EXPECT_SHA256_FLATPAK_$(up "$a")"; done
    drop_secret

    # The published repository (gh-pages): version 1.2.2, signed with key A, as the live one is.
    site=$w/base-site
    for ref in "app/$app_id/x86_64/stable" "runtime/$app_id.Locale/x86_64/stable" "runtime/$app_id.Debug/x86_64/stable"; do
        ostree --repo="$site/repo" fake-commit "$ref" "published 1.2.2 $ref" > /dev/null
    done
    flatpak build-sign --gpg-sign="$(cat "$keys/a/fpr")" --gpg-homedir="$keys/a" "$site/repo" "$app_id" stable
    flatpak build-sign --gpg-sign="$(cat "$keys/a/fpr")" --gpg-homedir="$keys/a" --runtime "$site/repo" "$app_id.Locale" stable
    flatpak build-sign --gpg-sign="$(cat "$keys/a/fpr")" --gpg-homedir="$keys/a" --runtime "$site/repo" "$app_id.Debug" stable
    GNUPGHOME=$keys/a GPG_KEY_ID=$(cat "$keys/a/fpr") "$repo_root/build/flatpak/publish-repo.sh" "$site" "$SITE_URL"
    git -C "$site" init -q --initial-branch=gh-pages
    git -C "$site" add -A
    git -C "$site" commit -q -m "Flatpak repository for v1.2.2"
    git -C "$site" push -q "$origin" HEAD:refs/heads/gh-pages
    base_sha=$(git -C "$site" rev-parse HEAD)
}

# What the build jobs do: export a build onto a clone of gh-pages, take the commits out, build the files.
build_leg() { # <arch> [<commit text>, default "built 1.2.3"]: a build-flatpak leg: a clone of gh-pages in $w/pages-<arch>, the build's app commit, the export to $w/commits/<arch>
    rm -rf "$w/pages-$1"
    git clone -q --depth 1 --branch gh-pages "file://$origin" "$w/pages-$1"
    ostree --repo="$w/pages-$1/repo" fake-commit "app/$app_id/$1/stable" "${2-built 1.2.3}" > /dev/null
    run env KUICKSHARE_FLATPAK_ARCH="$1" "$rel/export-flatpak-commits.sh" "$w/pages-$1" "$w/commits/$1"
}
build_leg_empty() { # <arch> <branch> <commit text>: a leg built on an empty folder (the first release, which has no gh-pages, or a candidate)
    rm -rf "$w/pages-$1"
    mkdir "$w/pages-$1"
    ostree --repo="$w/pages-$1/repo" fake-commit "app/$app_id/$1/$2" "$3" > /dev/null
    run env KUICKSHARE_FLATPAK_ARCH="$1" "$rel/export-flatpak-commits.sh" "$w/pages-$1" "$w/commits/$1"
}
build_jobs() {
    rm -rf "$w/commits" "$w/dist"
    for a in $arches; do build_leg "$a"; done
    make_assets "$w/dist" 1.2.3
    job_prepare
}
hashes_of_dist() {
    EXPECT_SHA256_APPIMAGE=$(sha256_of "$w/dist/KuickShare-x86_64.AppImage")
    EXPECT_SHA256_ZSYNC=$(sha256_of "$w/dist/KuickShare-x86_64.AppImage.zsync")
    EXPECT_SHA256_TARBALL=$(sha256_of "$w/dist/KuickShare-x86_64.tar.gz")
    export EXPECT_SHA256_APPIMAGE EXPECT_SHA256_ZSYNC EXPECT_SHA256_TARBALL
    for a in $arches; do set_var "EXPECT_SHA256_FLATPAK_$(up "$a")" "$(sha256_of "$w/dist/KuickShare-$a.flatpak")"; done
}
# The pins the build legs report: the hash of the refs.txt (and of the commits archive) of every arch.
refs_pins() { for a in $arches; do set_var "EXPECT_REFS_SHA256_$(up "$a")" "$(sha256_of "$w/commits/$a/refs.txt")"; done; }
commits_pins() { for a in $arches; do set_var "EXPECT_COMMITS_SHA256_$(up "$a")" "$(sha256_of "$w/commits/$a/flatpak-commits.tar")"; done; }

# The jobs after the build, each leaves its status in $rc.
job_validate() { run "$rel/check-version.sh"; }
job_verify() {
    rm -rf "$w/assets"
    mkdir "$w/assets"
    cp "$w/dist"/* "$w/assets/"
    hashes_of_dist
    run "$rel/verify-assets.sh" "$w/assets"
}
job_prepare() { # the keyless job that finishes the repository unsigned
    rm -rf "$w/prepared" "$w/prepare.gho"
    commits_pins
    refs_pins
    run env GITHUB_OUTPUT="$w/prepare.gho" "$rel/prepare-flatpak-repo.sh" "$w/commits" "$w/prepared"
    cp "$work/last.out" "$w/prepare.out"
}
# The jobs check-flatpak (--check, no secret, from the files of prepare and the hashes it reported), sign-flatpak (--unpack
# without the secret, then --sign with it, from the files of the check and the hashes it reported, nothing else) and
# finish-flatpak. job_sign runs them in a row and stops at the first that fails, with its status in $rc.
out_of() { sed -n "s/^$2=//p" "$1"; } # a value a job wrote to its GITHUB_OUTPUT
job_check() {
    rm -rf "$w/checked" "$w/signwork" "$w/signed-repo" "$w/signed" "$w/check.gho" "$w/sign.gho"
    EXPECT_PREPARED_SHA256=$(out_of "$w/prepare.gho" prepared_sha256)
    EXPECT_SIGNLIST_SHA256=$(out_of "$w/prepare.gho" signlist_sha256)
    refs_pins
    EXPECT_BASE_SHA=$(out_of "$w/prepare.gho" base_sha)
    EXPECT_HEADS_SHA256=$(out_of "$w/prepare.gho" heads_sha256)
    export EXPECT_PREPARED_SHA256 EXPECT_SIGNLIST_SHA256 EXPECT_BASE_SHA EXPECT_HEADS_SHA256
    run env GITHUB_OUTPUT="$w/check.gho" "$rel/sign-flatpak-repo.sh" --check "$w/prepared/prepared.tar" "$w/prepared/sign-list.txt" "$w/commits" "$w/checked"
}
# What the sign job has: the artifact of the check job with the hash of its output, the build's refs.txt, and the hashes that
# prepare-flatpak and build-flatpak reported for the sign list and refs.txt; not the prepared site, not the environment of the check.
sign_side() { run env -u EXPECT_PREPARED_SHA256 -u EXPECT_BASE_SHA "$@"; }
unpack_pinned() { # <checked-repo.tar hash> <sign list hash> [<refs.txt hash> [<heads hash>]]: the keyless step of the sign job, with the pins it was given
    rm -rf "$w/signwork"
    sign_side EXPECT_CHECKED_SHA256="$1" EXPECT_SIGNLIST_SHA256="$2" EXPECT_REFS_SHA256_X86_64="${3-$(sha256_of "$w/commits/x86_64/refs.txt")}" \
        EXPECT_HEADS_SHA256="${4-$(out_of "$w/prepare.gho" heads_sha256)}" \
        "$rel/sign-flatpak-repo.sh" --unpack "$w/checked/checked-repo.tar" "$w/checked/sign-list.txt" "$w/commits" "$w/signwork"
}
job_unpack() { unpack_pinned "$(out_of "$w/check.gho" checked_sha256)" "$(out_of "$w/prepare.gho" signlist_sha256)"; }
job_sign_step() { # <key name>: the step with the secret
    use_secret "${1:-a}"
    sign_side GITHUB_OUTPUT="$w/sign.gho" "$rel/sign-flatpak-repo.sh" --sign "$w/signwork" "$w/signed-repo"
    drop_secret
}
job_sign_key() { # <key name>: unpack, then the step with the secret
    job_unpack
    if [ "$rc" -eq 0 ]; then job_sign_step "${1:-a}"; fi
}
job_finish() {
    EXPECT_PREPARED_SHA256=$(out_of "$w/prepare.gho" prepared_sha256)
    EXPECT_SIGNLIST_SHA256=$(out_of "$w/prepare.gho" signlist_sha256)
    EXPECT_SIGNED_SHA256=$(out_of "$w/sign.gho" signed_sha256)
    refs_pins
    EXPECT_BASE_SHA=$(out_of "$w/prepare.gho" base_sha)
    export EXPECT_PREPARED_SHA256 EXPECT_SIGNLIST_SHA256 EXPECT_SIGNED_SHA256 EXPECT_BASE_SHA
    run env GITHUB_OUTPUT="$w/finish.gho" "$rel/finish-flatpak-repo.sh" "$w/prepared/prepared.tar" "$w/prepared/sign-list.txt" "$w/signed-repo/signed-repo.tar" "$w/commits" "$w/signed"
}
job_check_bundle() { # [<bundle> [<refs.txt>]] [with cb_arch, default x86_64, and cb_host, default that arch]: the check-bundle job of that arch (on a host of it), with the hashes finish-flatpak and build-flatpak reported
    cb_a=${cb_arch-x86_64}
    cb_bundle=${1:-$w/signed/KuickShare-$cb_a.flatpak}
    cb_refs=${2:-$w/commits/$cb_a/refs.txt}
    cb_hash=$(sha256_of "$cb_bundle")
    [ -n "${1-}" ] || cb_hash=$(out_of "$w/finish.gho" "flatpak_sha256_$cb_a" | tail -n 1)
    run env KUICKSHARE_FLATPAK_ARCH="$cb_a" FAKE_FLATPAK_DEFAULT_ARCH="${cb_host:-$cb_a}" EXPECT_SHA256_FLATPAK="$cb_hash" EXPECT_REFS_SHA256="$(sha256_of "$cb_refs")" \
        "$rel/check-flatpak-bundle.sh" "$cb_bundle" "$cb_refs"
}
job_check_bundle_of() { cb_arch=$1; job_check_bundle; cb_arch=x86_64; } # <arch>: with the bundle finish built for it
job_after_finish() { # check-bundle of every arch, then verify, which runs last in the release: the bundles of the release are the ones finish built
    for a in $arches; do
        check "finish reported the hash of the $a bundle it built (flatpak_sha256_$a)" same "$(out_of "$w/finish.gho" "flatpak_sha256_$a" | tail -n 1)" "$(sha256_of "$w/signed/KuickShare-$a.flatpak")"
    done
    for a in $arches; do
        job_check_bundle_of "$a"
        [ "$rc" -eq 0 ] || return 0
    done
    if [ -d "$w/assets" ]; then
        for a in $arches; do cp "$w/signed/KuickShare-$a.flatpak" "$w/dist/KuickShare-$a.flatpak"; done
        job_verify
    fi
    return 0
}
job_sign() { # <key name>
    job_check
    if [ "$rc" -eq 0 ]; then job_sign_key "${1:-a}"; fi
    if [ "$rc" -eq 0 ]; then job_finish; fi
    cp "$work/last.out" "$w/sign.out"
    if [ "$rc" -eq 0 ]; then job_after_finish; fi
}
tar_has() { tar -tf "$1" | grep -qx -e "$2"; } # a member of a tar (a basic regular expression)
prepared_has() { tar -tf "$w/prepared/prepared.tar" | grep -qx -e "$1"; }
prepared_file() { tar -xOf "$w/prepared/prepared.tar" "$1"; }
# The same job with another tag, commit or public key (the caller's own values are restored).
with_tag() { saved=$RELEASE_TAG; RELEASE_TAG=$1; export RELEASE_TAG; "$2"; RELEASE_TAG=$saved; export RELEASE_TAG; }
with_sha() { saved=$GITHUB_SHA; GITHUB_SHA=$1; export GITHUB_SHA; "$2"; GITHUB_SHA=$saved; export GITHUB_SHA; }
sign_with_pubkey() { saved=$SIGNING_PUBKEY; SIGNING_PUBKEY=$keys/$1/pub.asc; export SIGNING_PUBKEY; job_sign "$2"; SIGNING_PUBKEY=$saved; export SIGNING_PUBKEY; }
job_publish() {
    ASSETS_DIR=$w/assets
    EXPECT_SUMS_SHA256=$(sha256_of "$w/assets/SHA256SUMS")
    SITE_TAR=$w/signed/site.tar
    EXPECT_SITE_SHA256=$(sha256_of "$w/signed/site.tar")
    SITE_BASE_SHA=$base_sha
    export ASSETS_DIR EXPECT_SUMS_SHA256 SITE_TAR EXPECT_SITE_SHA256 SITE_BASE_SHA
    [ -n "$ATTEST_BY_HAND" ] || attest_assets
    run "$rel/publish.sh"
}
attest_assets() { # the attest job: the attestations of the files in $ASSETS_DIR, for this commit and this tag
    FAKE_GH_ATTESTED=$(for f in "$ASSETS_DIR"/*; do printf '%s,' "$(sha256_of "$f")"; done)
    FAKE_GH_ATTEST_COMMIT=$GITHUB_SHA
    FAKE_GH_ATTEST_REF=refs/tags/$RELEASE_TAG
    export FAKE_GH_ATTESTED FAKE_GH_ATTEST_COMMIT FAKE_GH_ATTEST_REF
}
job_post_publish() { run "$rel/post-publish.sh"; }
full_release() { # a release that goes right through, up to and including publish
    make_world "$1"
    build_jobs
    job_validate
    job_verify
    job_sign
    job_publish
}

cb_arch=x86_64
cb_host=
gen_key a
gen_key b
echo "TAP version 13"
echo "1..$total"

# ---- 1. the happy path ----
full_release 1
check "publish exits 0" rc_is 0
check "the release is published, has six assets and is the latest" state_is "published 6 latest"
check "the release notes list the metainfo items" file_has "$FAKE_GH_STATE" "What's Changed\\\\n\\\\n- First change with \`code\`."
check "the release notes link the changelog to the previous tag" file_has "$FAKE_GH_STATE" "Full Changelog\\*\\*: https://github.com/example/KuickShare/compare/v1.2.2\\.\\.\\.v1.2.3"
check "the AppImage was uploaded once" same "$(gh_count 'upload KuickShare-x86_64.AppImage')" 1
check "gh-pages is the new site" same "$(pages_file repo/summary)" "$(tar -xOf "$w/signed/site.tar" ./repo/summary)"
check "the old gh-pages is kept as gh-pages-previous" same "$(git -C "$origin" rev-parse refs/heads/gh-pages-previous)" "$base_sha"
check "prepare kept the GPGKey of the published repository" file_has "$w/prepare.out" "the GPGKey is the published one"
check "the new app commit sits on the published one" same "$(awk -F'\t' '$1 ~ /^app\// { print $3 }' "$w/commits/x86_64/refs.txt")" "$(ostree --repo="$site/repo" rev-parse "app/$app_id/x86_64/stable")"
check "the published legacy Locale ref is unchanged on gh-pages" same "$(pages_file "repo/refs/heads/runtime/$app_id.Locale/x86_64/stable")" "$(ostree --repo="$site/repo" rev-parse "runtime/$app_id.Locale/x86_64/stable")"
check "(and the new summary still lists it)" same "$(pages_file repo/summary | grep -c "^runtime/$app_id.Locale/x86_64/stable ")" 1
check "finish built the bundle from the signed repository, with the key and the Flathub runtime repository" file_has "$w/flatpak.log" "^build-bundle --arch=x86_64 --gpg-keys=[^ ]* --runtime-repo=https://dl.flathub.org/repo/flathub.flatpakrepo [^ ]* [^ ]* $app_id stable\$"
check "check-bundle installed it as a user would" file_has "$w/flatpak.log" "^install --user --noninteractive -y --no-deps --no-related --bundle "
check "the release has the bundle finish built, not the unsigned one of the build" same "$(sha256_of "$w/assets/KuickShare-x86_64.flatpak")" "$(sha256_of "$w/signed/KuickShare-x86_64.flatpak")"
check "publish verified the attestation of each of the six files first, with every flag" same "$(grep -c "^attestation verify [^ ]* --repo example/KuickShare --cert-identity https://github.com/example/KuickShare/.github/workflows/release.yml@refs/tags/v1.2.3 --source-digest $GITHUB_SHA --source-ref refs/tags/v1.2.3 --deny-self-hosted-runners\$" "$FAKE_GH_LOG")" 6
check "the draft was created on the commit of the run (--target)" file_has "$FAKE_GH_LOG" "^create-target $GITHUB_SHA\$"
check "(SHA256SUMS among them, before the release was created)" same "$(sed -n '1,/^create /p' "$FAKE_GH_LOG" | grep -c '^attestation verify')" 6
end_case "happy path: validate, sign, check-bundle, verify, attest, publish; release complete and latest, previous gh-pages kept"

# ---- 2. a missing artifact ----
make_world 2
build_jobs
rm "$w/dist/KuickShare-x86_64.AppImage.zsync"
job_verify
check "verify refuses a missing .zsync" rc_is 1
check "it says what is wrong" out_has "wrong set of files"
rm -rf "$w/assets"
mkdir "$w/assets"
cp "$w/dist"/* "$w/assets/"
ASSETS_DIR=$w/assets
EXPECT_SUMS_SHA256=0
SITE_TAR=$w/commits/x86_64/flatpak-commits.tar
EXPECT_SITE_SHA256=0
SITE_BASE_SHA=$base_sha
export ASSETS_DIR EXPECT_SUMS_SHA256 SITE_TAR EXPECT_SITE_SHA256 SITE_BASE_SHA
run "$rel/publish.sh"
check "publish refuses to start without all assets" rc_fails
check "and made no call to GitHub" gh_calls
check "gh-pages was not touched" same "$(pages_head)" "$base_sha"
end_case "missing artifact: verify and publish refuse, nothing is created or pushed"

# ---- 3. an extra artifact ----
make_world 3
build_jobs
echo surprise > "$w/dist/KuickShare-x86_64.exe"
job_verify
check "verify refuses an extra file" rc_is 1
check "it says what is wrong" out_has "wrong set of files"
rm "$w/dist/KuickShare-x86_64.exe"
job_verify
job_sign
echo surprise > "$w/assets/notes.txt"
job_publish
check "publish refuses an extra file too" rc_fails
check "and made no call to GitHub" gh_calls
end_case "extra artifact: refused by verify and by publish"

# ---- 4. checksum mismatches ----
make_world 4
build_jobs
job_verify
check "verify passes a consistent set" rc_is 0
rm -f "$w/assets/SHA256SUMS"
EXPECT_SHA256_TARBALL=$(echo changed | sha256sum | cut -d' ' -f1)
run "$rel/verify-assets.sh" "$w/assets"
check "verify refuses a hash that is not the one the build job reported" rc_is 1
check "(the message names the file)" out_has "KuickShare-x86_64.tar.gz has SHA-256"
rm -rf "$w/dist"
make_assets "$w/dist" 1.2.3
{ printf 'zsync: 0.6.2\nFilename: KuickShare-x86_64.AppImage\nLength: 5\nSHA-1: %s\n\n' "$(echo wrong | sha1sum | cut -d' ' -f1)"; printf 'body'; } > "$w/dist/KuickShare-x86_64.AppImage.zsync"
job_verify
check "verify refuses a .zsync of another AppImage" rc_is 1
check "(the message names the .zsync)" out_has "zsync"
rm -rf "$w/dist"
make_assets "$w/dist" 1.2.3 1.2.2
job_verify
check "verify refuses a tarball whose VERSION is not the tag's" rc_is 1
check "(the message names the VERSION file)" out_has "VERSION file"
rm -rf "$w/dist"
make_assets "$w/dist" 1.2.3
job_verify
job_sign
echo tampered >> "$w/assets/KuickShare-x86_64.tar.gz"
job_publish
check "publish refuses a file changed after verify" rc_fails
check "(SHA256SUMS no longer matches)" out_has "does not match"
check "and made no call to GitHub" gh_calls
echo tampered > "$w/assets/SHA256SUMS"
job_publish
check "publish refuses another SHA256SUMS" rc_fails
end_case "checksum mismatch: build hash, zsync, tarball VERSION, change after verify"

# ---- 5. tag and version ----
make_world 5
job_validate
check "the consistent tag passes" rc_is 0
git -C "$seed" tag -a v1.2.4 -m v1.2.4 "v1.2.3^{commit}"
git -C "$seed" push -q "$origin" v1.2.4
git -C "$w/checkout" fetch -q --tags origin
with_tag v1.2.4 job_validate
check "a tag that is not the version of the sources fails" rc_is 1
check "(the message names the file)" out_has "Cargo.toml says"
for bad in v1.2 1.2.3 'v1.2.3;id' v1.2.3-rc1 'v1.2.3 ' v1.2.3-rc.0 v1.2.3-rc.01 v1.2.3-beta.1 v1.2.3-rc. v1.2.3-rc.1-x; do
    with_tag "$bad" job_validate
    check "the tag '$bad' is refused as malformed" rc_is 2
done
echo more > "$seed/more.txt"
git -C "$seed" add -A
git -C "$seed" commit -q -m "More"
git -C "$seed" push -q "$origin" main
git -C "$w/checkout" pull -q --ff-only origin main
with_sha "$(git -C "$w/checkout" rev-parse HEAD)" job_validate
check "a commit the tag does not point to fails" rc_is 1
check "(the message names the tag)" out_has "the tag v1.2.3 points to"
with_sha "$(git -C "$w/checkout" rev-parse HEAD~1)" job_validate
check "a SHA that is not HEAD fails" rc_is 1
git -C "$seed" checkout -q -b side v1.2.3
echo side > "$seed/side.txt"
git -C "$seed" add -A
git -C "$seed" commit -q -m "Side"
git -C "$seed" tag -f -a v1.2.3 -m v1.2.3 > /dev/null
git -C "$seed" push -q -f "$origin" side v1.2.3
git -C "$w/checkout" fetch -q --force --tags origin
git -C "$w/checkout" checkout -q --detach "$(git -C "$seed" rev-parse side)"
with_sha "$(git -C "$seed" rev-parse side)" job_validate
check "a commit that is not on main fails" rc_is 1
check "(the message says so)" out_has "not on main"
# A tag that moves after the sign job: publish notices, before it creates anything.
make_world 6
build_jobs
job_verify
job_sign
echo moved > "$seed/moved.txt"
git -C "$seed" add -A
git -C "$seed" commit -q -m "Moved"
git -C "$seed" tag -f -a v1.2.3 -m v1.2.3 > /dev/null
git -C "$seed" push -q -f "$origin" v1.2.3
job_publish
check "publish refuses a tag that moved" rc_fails
check "(the message says where it points now)" out_has "points to"
check "and created no release" state_is none
end_case "tag and version mismatch: wrong version, malformed tags, wrong commit, not on main, tag moved before publish"

# ---- 5b. manual run: check-version.sh --current, no tag ----
make_world 5b
run env GITHUB_OUTPUT="$w/tag.gho" "$rel/check-version.sh"
check "a tag run writes the version, the tag and the branch" same "$(cat "$w/tag.gho")" "version=1.2.3
tag=v1.2.3
branch=stable"
git -C "$w/checkout" tag -d v1.2.3 > /dev/null
git -C "$seed" checkout -q -b side
echo side > "$seed/side.txt"
git -C "$seed" add -A
git -C "$seed" commit -q -m "Side"
git -C "$seed" push -q "$origin" side
git -C "$w/checkout" fetch -q origin side
side_sha=$(git -C "$seed" rev-parse side)
git -C "$w/checkout" checkout -q --detach "$side_sha"
job_current() { run env -u RELEASE_TAG GITHUB_SHA="${1-$side_sha}" GITHUB_OUTPUT="$w/current.gho" "$rel/check-version.sh" --current; }
rm -f "$w/current.gho"
job_current
check "with no tag, off main, it passes" rc_is 0
check "it writes the version of the sources" file_has "$w/current.gho" "^version=1.2.3$"
check "and the tag v<version>" file_has "$w/current.gho" "^tag=v1.2.3$"
check "and the branch stable" file_has "$w/current.gho" "^branch=stable$"
rm -f "$w/current.gho"
run env GITHUB_SHA="$side_sha" GITHUB_OUTPUT="$w/current.gho" "$rel/check-version.sh" --current
check "a RELEASE_TAG in the environment is refused as bad input" rc_is 2
check "and nothing is written" not test -e "$w/current.gho"
run env -u RELEASE_TAG GITHUB_SHA="$side_sha" "$rel/check-version.sh" --other
check "an unknown option is refused as bad input" rc_is 2
job_current "$(git -C "$seed" rev-parse main)"
check "a SHA that is not HEAD fails" rc_is 1
check "(the message names both commits)" out_has "HEAD is $side_sha"
job_current not-a-sha
check "a SHA that is not a commit id is refused as bad input" rc_is 2
sed -i 's/^version = "1.2.3"/version = "1.2.4"/' "$w/checkout/Cargo.toml"
job_current
check "Cargo.toml and CMakeLists.txt that differ fail" rc_is 1
check "(the message names both files)" out_has "Cargo.toml says '1.2.4', src/shell/CMakeLists.txt says '1.2.3'"
git -C "$w/checkout" checkout -q -- Cargo.toml
sed -i 's/<release version="1.2.3"/<release version="1.2.4"/' "$w/checkout/data/$app_id.metainfo.xml"
job_current
check "a metainfo that differs fails" rc_is 1
check "(the message names the metainfo)" out_has "metainfo is '1.2.4'"
git -C "$w/checkout" checkout -q -- "data/$app_id.metainfo.xml"
job_current
check "the untouched sources pass again" rc_is 0
end_case "manual run: --current passes with no tag and off main; refuses a tag in the environment, a SHA that is not HEAD, files that disagree"

# ---- 5p. pre-tag gate: check-version.sh --pre-tag, the release commit on main and the tag not pushed yet ----
release_world() { # <number> [<version>, default 1.3.0]: a world whose main has a commit that releases the version (Cargo.lock too), checked out, its tag not made
    make_world "$1"
    rel_version=${2-1.3.0}
    sed -i "s/^version = \"1.2.3\"/version = \"$rel_version\"/" "$seed/Cargo.toml"
    sed -i "s/VERSION 1.2.3/VERSION $rel_version/" "$seed/src/shell/CMakeLists.txt"
    sed -i "s/<release version=\"1.2.3\"/<release version=\"$rel_version\"/" "$seed/data/$app_id.metainfo.xml"
    printf '[[package]]\nname = "kuickshare-core"\nversion = "%s"\n' "$rel_version" > "$seed/Cargo.lock"
    git -C "$seed" add -A
    git -C "$seed" commit -q -m "Release $rel_version"
    git -C "$seed" push -q "$origin" main
    git -C "$w/checkout" pull -q --ff-only origin main
    pre_sha=$(git -C "$w/checkout" rev-parse HEAD)
}
job_pretag() { run env RELEASE_TAG="${1-v$rel_version}" GITHUB_SHA="${2-$pre_sha}" "$rel/check-version.sh" --pre-tag; }
release_world 5p
job_pretag
check "a release commit on main with a free tag passes" rc_is 0
check "(the message says the tag is free)" out_has "v1.3.0 is free"
run env RELEASE_TAG=v1.3.0 GITHUB_SHA="$pre_sha" "$rel/check-version.sh" --pre-tag --current
check "two modes are refused as bad input" rc_is 2
job_pretag v1.3
check "a malformed tag is refused as bad input" rc_is 2
job_pretag v1.4.0
check "a tag that is not the version of the sources fails" rc_is 1
check "(the message names the file)" out_has "Cargo.toml says"
echo "unrelated" > "$w/checkout/other.txt"
job_pretag
check "a file that is not a version file does not matter" rc_is 0
rm "$w/checkout/other.txt"
end_case "pre-tag: passes with a free tag, the sources at the version and HEAD on the given commit; refuses two modes, a malformed tag, another version"

release_world 5q
git -C "$w/checkout" tag v1.3.0
job_pretag
check "a tag that exists in the clone fails" rc_is 1
check "(the message says so)" out_has "the tag v1.3.0 exists in the clone"
git -C "$w/checkout" tag -d v1.3.0 > /dev/null
git -C "$seed" tag -a v1.3.0 -m v1.3.0
git -C "$seed" push -q "$origin" v1.3.0
job_pretag
check "a tag that exists only on origin fails" rc_is 1
check "(the message says so)" out_has "the tag v1.3.0 exists on origin"
git -C "$seed" push -q "$origin" :refs/tags/v1.3.0
job_pretag
check "it passes again once the tag is gone from origin" rc_is 0
origin_url=$(git -C "$w/checkout" remote get-url origin)
git -C "$w/checkout" remote set-url origin "$w/missing.git"
job_pretag
check "an origin that cannot be read fails, it does not pass" rc_is 1
check "(the message says so)" out_has "could not read the refs of origin"
git -C "$w/checkout" remote set-url origin "$origin_url"
job_pretag
check "it passes again with origin back" rc_is 0
end_case "pre-tag: refuses a tag that exists in the clone and one that exists only on origin; fails closed when origin cannot be read"

release_world 5r
git -C "$seed" tag -a v1.4.0-rc.1 -m v1.4.0-rc.1
git -C "$seed" push -q "$origin" v1.4.0-rc.1
job_pretag
check "a prerelease tag above the version does not count" rc_is 0
git -C "$seed" tag -a v1.4.0 -m v1.4.0
git -C "$seed" push -q "$origin" v1.4.0
job_pretag
check "a newer release tag on origin that the clone has not fetched fails" rc_is 1
check "(the message names it)" out_has "the newest release tag is v1.4.0"
git -C "$seed" push -q "$origin" :refs/tags/v1.4.0
git -C "$seed" tag -a v1.10.0 -m v1.10.0
git -C "$seed" push -q "$origin" v1.10.0
job_pretag
check "v1.10.0 is above 1.3.0 (numeric order, not text order)" rc_is 1
check "(the message names it)" out_has "the newest release tag is v1.10.0"
end_case "pre-tag: refuses a version below the newest release tag of origin, fetched or not, in numeric order; a prerelease tag above it does not count"

release_world 5s
git -C "$seed" commit -q --allow-empty -m "Next"
git -C "$seed" push -q "$origin" main
git -C "$w/checkout" fetch -q origin
next_sha=$(git -C "$w/checkout" rev-parse origin/main)
job_pretag v1.3.0 "$next_sha"
check "a HEAD that is not the given main commit fails" rc_is 1
check "(the message names both commits)" out_has "HEAD is $pre_sha, the run is for $next_sha"
git -C "$w/checkout" merge -q --ff-only origin/main
job_pretag v1.3.0 "$next_sha"
check "it passes once HEAD is that commit" rc_is 0
end_case "pre-tag: refuses a HEAD that is not the given main commit"

release_world 5t
for f in Cargo.toml Cargo.lock src/shell/CMakeLists.txt "data/$app_id.metainfo.xml"; do
    echo "# edit" >> "$w/checkout/$f"
    job_pretag
    check "an uncommitted change to $f fails" rc_is 1
    check "(the message says so)" out_has "a version file has uncommitted changes"
    git -C "$w/checkout" checkout -q -- "$f"
done
printf '# staged\n' >> "$w/checkout/Cargo.lock"
git -C "$w/checkout" add Cargo.lock
job_pretag
check "a staged change to Cargo.lock fails" rc_is 1
git -C "$w/checkout" reset -q --hard
job_pretag
check "the clean sources pass again" rc_is 0
end_case "pre-tag: refuses an uncommitted change to any of the four version files, staged or not"

release_world 5u 1.10.0
git -C "$seed" tag -a v1.9.0 -m v1.9.0
git -C "$seed" push -q "$origin" v1.9.0
job_pretag
check "1.10.0 is above v1.9.0 (numeric order, not text order)" rc_is 0
git -C "$seed" tag -a v1.11.0 -m v1.11.0
git -C "$seed" push -q "$origin" v1.11.0
job_pretag
check "1.10.0 is below v1.11.0" rc_is 1
end_case "pre-tag: compares versions in numeric order"

release_world 5v
git -C "$seed" checkout -q -b side
git -C "$seed" commit -q --allow-empty -m "Side"
git -C "$seed" push -q "$origin" side
git -C "$w/checkout" fetch -q origin side
side_sha=$(git -C "$seed" rev-parse side)
git -C "$w/checkout" checkout -q --detach "$side_sha"
job_pretag v1.3.0 "$side_sha"
check "HEAD and GITHUB_SHA on a branch commit that is not the main of origin fail" rc_is 1
check "(the message says so)" out_has "$side_sha is not the main of origin ($pre_sha)"
git -C "$w/checkout" checkout -q --detach "$pre_sha"
git -C "$seed" checkout -q main
git -C "$seed" commit -q --allow-empty -m "Next"
git -C "$seed" push -q "$origin" main
job_pretag v1.3.0 "$pre_sha"
check "a local origin/main that is behind the main of origin fails" rc_is 1
check "(the message names the commit of origin)" out_has "is not the main of origin ($(git -C "$seed" rev-parse main))"
git -C "$origin" branch -m main moved
job_pretag v1.3.0 "$pre_sha"
check "an origin without a main fails" rc_is 1
check "(the message says so)" out_has "origin has no refs/heads/main"
git -C "$origin" branch -m moved main
git -C "$w/checkout" fetch -q origin
git -C "$w/checkout" merge -q --ff-only origin/main
job_pretag v1.3.0 "$(git -C "$w/checkout" rev-parse origin/main)"
check "it passes with the main of origin" rc_is 0
end_case "pre-tag: the commit must be the main of origin: refuses a branch commit, a stale origin/main, an origin without main"

# ---- 6. failed build and failed sign ----
make_world 7
git clone -q --depth 1 --branch gh-pages "file://$origin" "$w/pages-empty"
run "$rel/export-flatpak-commits.sh" "$w/pages-empty" "$w/commits-empty"
check "a build that exported nothing fails" rc_is 1
check "(the message says so)" out_has "added no commit"
git clone -q --depth 1 --branch gh-pages "file://$origin" "$w/pages-orphan"
FAKE_OSTREE_ORPHAN=1 ostree --repo="$w/pages-orphan/repo" fake-commit "app/$app_id/x86_64/stable" "orphan build" > /dev/null
run "$rel/export-flatpak-commits.sh" "$w/pages-orphan" "$w/commits-orphan"
check "a commit that does not follow the published one exits 3" rc_is 3
build_jobs
job_sign
check "sign with the right key works" rc_is 0
check "(and leaves no keyring or scratch directory behind)" no_leftovers
check "(a client with only the public key accepted it in finish)" file_has "$w/sign.out" "a client with only the public key accepts"
check "(the signed site has the signature of the summary)" tar -tf "$w/signed/site.tar" ./repo/summary.sig > /dev/null
job_sign b
check "sign with a key that is not the committed one is refused" rc_is 2
check "(the message names the problem)" out_has "refusing to sign"
check "(no keyring is left)" no_leftovers
check "(nothing was signed)" not test -e "$w/signed-repo/signed-repo.tar"
sign_with_pubkey b a
check "sign with a public key that is not the secret's is refused" rc_is 2
check "(no keyring is left)" no_leftovers
sign_with_pubkey b b
check "a new key, not the published one, signs, and finish refuses the site" rc_is 1
check "(the message says the GPGKey is not the key)" out_has "byte for byte"
check "(no keyring is left)" no_leftovers
check "(no site was written)" not test -e "$w/signed/site.tar"
FAKE_FLATPAK_LEAK=summary
export FAKE_FLATPAK_LEAK
job_sign
unset FAKE_FLATPAK_LEAK
check "sign refuses to archive a repository whose summary holds key material" rc_is 1
check "(the message says so)" out_has "key material found"
check "(nothing was signed)" not test -e "$w/signed-repo/signed-repo.tar"
check "(no keyring is left)" no_leftovers
FAKE_FLATPAK_LEAK=stray
export FAKE_FLATPAK_LEAK
job_sign
unset FAKE_FLATPAK_LEAK
check "sign refuses to archive a repository with a file it did not have" rc_is 1
check "(the message names the file)" out_has "leak.txt"
check "(nothing was signed)" not test -e "$w/signed-repo/signed-repo.tar"
check "(no keyring is left)" no_leftovers
FAKE_FLATPAK_LEAK="link"
export FAKE_FLATPAK_LEAK
job_sign
unset FAKE_FLATPAK_LEAK
check "sign refuses to archive a repository with a link it did not have" rc_is 1
check "(the message names the link)" out_has "leak-link"
check "(nothing was signed)" not test -e "$w/signed-repo/signed-repo.tar"
FAKE_FLATPAK_LEAK=inplace
export FAKE_FLATPAK_LEAK
job_sign
unset FAKE_FLATPAK_LEAK
check "sign refuses a file overwritten with key material, whose name and size did not change" rc_is 1
check "(the message says so)" out_has "key material found"
check "(nothing was signed)" not test -e "$w/signed-repo/signed-repo.tar"
check "(no keyring is left)" no_leftovers
job_check
job_unpack
run "$rel/sign-flatpak-repo.sh" --sign "$w/signwork" "$w/signed-repo"
check "sign without the secret exits 2" rc_is 2
check "(the message names the secret)" out_has "FLATPAK_GPG_PRIVATE_KEY"
check "(no keyring is left)" no_leftovers
git clone -q "file://$origin" "$w/other"
git -C "$w/other" checkout -q gh-pages
echo other > "$w/other/other.txt"
git -C "$w/other" add -A
git -C "$w/other" commit -q -m "Another release"
git -C "$w/other" push -q origin gh-pages
job_sign
check "sign refuses when gh-pages moved since the build (stale base)" rc_is 3
check "(no keyring is left)" no_leftovers
end_case "failed build and failed sign: nothing exported, wrong parent, wrong key, wrong public key, new key, key material, no secret, stale base; keyring always gone"

# ---- 6e. review findings: config, bindings, unlisted refs, tampered base ----
add_published_ref() { # an unlisted ref on gh-pages with a parent, signed with key A, summary made again (as an earlier release would): the only one a release carries is the legacy Locale ref
    extra=runtime/$app_id.Locale/x86_64/stable
    rm -rf "$w/pubx"
    git clone -q "file://$origin" "$w/pubx"
    git -C "$w/pubx" checkout -q gh-pages
    mkdir -p "$w/pubx/repo/refs/heads" "$w/pubx/repo/refs/mirrors" "$w/pubx/repo/refs/remotes" "$w/pubx/repo/tmp"
    extra_parent=$(ostree --repo="$w/pubx/repo" fake-commit "$extra" "other 1")
    extra_head=$(ostree --repo="$w/pubx/repo" fake-commit "$extra" "other 2")
    ostree --repo="$w/pubx/repo" gpg-sign --gpg-homedir="$keys/a" "$extra_parent" "$(cat "$keys/a/fpr")"
    ostree --repo="$w/pubx/repo" gpg-sign --gpg-homedir="$keys/a" "$extra_head" "$(cat "$keys/a/fpr")"
    GNUPGHOME=$keys/a GPG_KEY_ID=$(cat "$keys/a/fpr") "$repo_root/build/flatpak/publish-repo.sh" "$w/pubx" "$SITE_URL"
    git -C "$w/pubx" add -A
    git -C "$w/pubx" commit -q -m "The legacy Locale ref, at a later commit"
    git -C "$w/pubx" push -q origin gh-pages
    base_sha=$(git -C "$w/pubx" rev-parse HEAD)
}
rehash_prepared() { sed -i '/^prepared_sha256=/d; /^signlist_sha256=/d' "$w/prepare.gho"; { echo "prepared_sha256=$(sha256_of "$w/prepared/prepared.tar")"; echo "signlist_sha256=$(sha256_of "$w/prepared/sign-list.txt")"; } >> "$w/prepare.gho"; }
tamper_prepared() { # <shell command run in the unpacked site>: a compromised prepare job
    rm -rf "$w/x"
    mkdir "$w/x"
    tar -xf "$w/prepared.orig/prepared.tar" -C "$w/x"
    (cd "$w/x/site/repo" && eval "$1")
    tar -C "$w/x" -cf "$w/prepared/prepared.tar" site
    rehash_prepared
}
make_world 24
add_published_ref
build_jobs
check "prepare accepts a published repository whose legacy Locale ref has a history" rc_is 0
check "(and verified the published repository with the pinned key)" file_has "$w/prepare.out" "verify with the pinned key"
check "the legacy Locale is not on the sign list" not file_has "$w/prepared/sign-list.txt" "Locale"
cp -a "$w/prepared" "$w/prepared.orig"
cp "$w/prepare.gho" "$w/prepare.gho.orig"
app_ref=app/$app_id/x86_64/stable
app_commit=$(awk -F'\t' -v r="$app_ref" '$1 == r { print $2 }' "$w/commits/x86_64/refs.txt")
restore_prepared() { rm -rf "$w/prepared"; cp -a "$w/prepared.orig" "$w/prepared"; cp "$w/prepare.gho.orig" "$w/prepare.gho"; }
objfile() { printf 'objects/%s/%s.commit' "$(printf '%s' "$1" | cut -c1-2)" "${1#??}"; }

job_sign
check "an honest run goes through" rc_is 0
# config
tamper_prepared 'printf "[remote \"evil\"]\nurl=file:///etc\ngpg-verify=false\n" >> config'
job_check
check "--check refuses a config with a remote" rc_is 2
check "(the message says so)" out_has "config of the repository"
restore_prepared
tamper_prepared 'echo "gpg-verify=false" >> config'
job_check
check "--check refuses a config with another key" rc_is 2
restore_prepared
# the old summary is gone before the key is used
job_check
check "the old summary files are not in the checked repository" not tar_has "$w/checked/checked-repo.tar" 'repo/summary[^/]*\|repo/summaries.*'
check "(and no scratch directory content)" not tar_has "$w/checked/checked-repo.tar" 'repo/tmp/.'
check "the checked repository holds repo/ and nothing else" same "$(tar -tf "$w/checked/checked-repo.tar" | grep -vc '^repo/')" 0
# binding of a listed commit
tamper_prepared "sed -i 's|^binding=.*|binding=app/other.app/x86_64/stable|' $(objfile "$app_commit")"
job_check
check "--check refuses a listed commit bound to another ref" rc_is 1
check "(the message says so)" out_has "not bound to its own ref"
restore_prepared
tamper_prepared "sed -i '/^binding=/d' $(objfile "$app_commit")"
job_check
check "--check refuses a listed commit with no binding" rc_is 1
restore_prepared
# a signature already on a listed commit
tamper_prepared "touch $(objfile "$app_commit" | sed 's/\.commit$/.commitmeta/')"
job_check
check "--check refuses a listed commit that has a signature" rc_is 1
restore_prepared
# an unlisted ref rolled back or dropped, which a compromised prepare job would do and the new summary would vouch for
tamper_prepared "printf '%s\n' $extra_parent > refs/heads/$extra"
job_sign
check "--check refuses a ref that was rolled back, though it is not on the list" rc_is 1
check "(the message says so)" out_has "not on the sign list"
check "(nothing was signed)" not test -e "$w/signed-repo/signed-repo.tar"
restore_prepared
tamper_prepared "mkdir -p refs/heads/app/new.app/x86_64; printf '%s\n' $extra_head > refs/heads/app/new.app/x86_64/stable"
job_sign
check "--check refuses a ref that is new and not on the list" rc_is 1
restore_prepared
# the appstream commit continues the published one, or the key does not sign
tamper_prepared "FAKE_OSTREE_ORPHAN=1 ostree --repo=. fake-commit appstream/x86_64 evil > ../../newappstream"
sed -i "s/^\(appstream\/x86_64\t\).*/\1$(cat "$w/x/newappstream")/" "$w/prepared/sign-list.txt"
rehash_prepared
job_sign
check "--check refuses an appstream commit that does not continue the published one" rc_is 1
check "(the message says so)" out_has "does not continue the published commit"
restore_prepared
tamper_prepared "mkdir deltas; echo x > deltas/x"
job_sign
check "--check refuses static deltas" rc_is 1
check "(the message says so)" out_has "static deltas"
restore_prepared
tamper_prepared "touch 'we\\ird'"
job_sign
check "--check refuses a member name with a backslash" rc_is 2
check "(the message says so)" out_has "characters outside"
restore_prepared
tamper_prepared "echo '# changed' >> ../kuickshare.flatpakref"
job_sign
check "finish refuses a changed file outside repo/" rc_is 1
check "(the message says so)" out_has "outside repo/"
restore_prepared
tamper_prepared "echo x > ../extra.html"
job_sign
check "finish refuses an extra file outside repo/" rc_is 1
restore_prepared
tamper_prepared "rm refs/heads/$extra"
job_sign
check "finish refuses a ref that was dropped" rc_is 1
check "(the message says so)" out_has "is missing in the repository"
restore_prepared
# refs that `ostree refs` does not list, and a new ref whose name matches a published one only as a pattern
tamper_prepared "mkdir -p refs/mirrors/org.example; printf '%s\n' $extra_head > refs/mirrors/org.example/x"
job_sign
check "--check refuses a ref under refs/mirrors" rc_is 1
check "(the message says so)" out_has "refs/mirrors"
restore_prepared
# runtime.<id>.Locale/x86_64/stable: as a regex it matches the published runtime/<id>.Locale/x86_64/stable
dotted=$(printf '%s' "$extra" | sed 's|^runtime/|runtime.|')
tamper_prepared "mkdir -p refs/heads/$(dirname "$dotted"); printf '%s\n' $extra_head > refs/heads/$dotted"
job_sign
check "--check refuses a new ref that matches a published one only as a pattern" rc_is 1
check "(the message says so)" out_has "not on the sign list"
restore_prepared
# a listed commit with another binding, after the signature step
job_check
job_sign_key
job_finish
check "finish accepts the honest signed repository" rc_is 0
rm -rf "$w/y"
mkdir "$w/y"
tar -xf "$w/signed-repo/signed-repo.tar" -C "$w/y"
sed -i 's|^binding=.*|binding=app/other.app/x86_64/stable|' "$w/y/repo/$(objfile "$app_commit")"
tar -C "$w/y" -cf "$w/signed-repo/signed-repo.tar" repo
sed -i '/^signed_sha256=/d' "$w/sign.gho"
echo "signed_sha256=$(sha256_of "$w/signed-repo/signed-repo.tar")" >> "$w/sign.gho"
rm -rf "$w/signed"
job_finish
check "finish refuses a listed commit bound to another ref" rc_is 1
check "(the message says so)" out_has "not bound to its own ref"
check "(no site was written)" not test -e "$w/signed/site.tar"
end_case "review findings: config, bindings, a signature already there, rolled-back and dropped unlisted refs"

make_world 25
git clone -q "file://$origin" "$w/pubx"
git -C "$w/pubx" checkout -q gh-pages
echo tampered >> "$w/pubx/repo/summary"
git -C "$w/pubx" commit -q -a -m "Tampered"
git -C "$w/pubx" push -q origin gh-pages
base_sha=$(git -C "$w/pubx" rev-parse HEAD)
build_jobs
check "prepare refuses a published summary that the pinned key did not sign" rc_is 2
check "(the message says so)" out_has "does not verify with the pinned key"
check "(nothing was written)" not test -e "$w/prepared/prepared.tar"
end_case "tampered gh-pages: the base is verified with the pinned key before anything is built on it"

# ---- 6g. gh-pages with refs/heads moved and the old signed summary kept ----
make_world 26
git clone -q "file://$origin" "$w/pubx"
git -C "$w/pubx" checkout -q gh-pages
mkdir -p "$w/pubx/repo/refs/heads" "$w/pubx/repo/refs/mirrors" "$w/pubx/repo/refs/remotes" "$w/pubx/repo/tmp"
evil=$(ostree --repo="$w/pubx/repo" fake-commit "app/$app_id/x86_64/stable" "evil")
ostree --repo="$w/pubx/repo" gpg-sign --gpg-homedir="$keys/a" "$evil" "$(cat "$keys/a/fpr")"
git -C "$w/pubx" add -A
git -C "$w/pubx" commit -q -m "Moved a ref, summary unchanged"
git -C "$w/pubx" push -q origin gh-pages
base_sha=$(git -C "$w/pubx" rev-parse HEAD)
build_jobs
check "prepare refuses a gh-pages whose refs are not those of its signed summary" rc_is 2
check "(the message says so)" out_has "not the refs and commits of its signed summary"
check "(nothing was written)" not test -e "$w/prepared/prepared.tar"
end_case "gh-pages with a ref moved under a valid signed summary: refused"

# ---- 6h. gh-pages with a link under refs/mirrors ----
# git keeps symbolic links; `ostree refs` and a search for plain files do not see one. (In a tar the link is refused by tar_safe,
# so only prepare, which works on the clone itself, depends on the check of ref_map.)
make_world 27
git clone -q "file://$origin" "$w/pubx"
git -C "$w/pubx" checkout -q gh-pages
mkdir -p "$w/pubx/repo/refs/mirrors/org.example"
ln -s "../../heads/app/$app_id/x86_64/stable" "$w/pubx/repo/refs/mirrors/org.example/x"
git -C "$w/pubx" add -A
git -C "$w/pubx" commit -q -m "A link under refs/mirrors"
git -C "$w/pubx" push -q origin gh-pages
base_sha=$(git -C "$w/pubx" rev-parse HEAD)
build_jobs
check "prepare refuses a gh-pages with a link under refs/mirrors" rc_is 1
check "(the message says so)" out_has "refs/mirrors"
check "(nothing was written)" not test -e "$w/prepared/prepared.tar"
end_case "gh-pages with a symbolic link under refs/mirrors: refused by the check itself, not by a later tar check"

# ---- 6i. the same key (fingerprint) with other bytes ----
# A renewed expiry or an added user id: the fingerprint is the same, the bytes clients imported are not.
make_world 28
mkdir -m 700 "$keys/a2"
cp "$keys/a/pubring.kbx" "$keys/a2/"
cp -r "$keys/a/private-keys-v1.d" "$keys/a2/"
GNUPGHOME=$keys/a2 gpg --batch --pinentry-mode loopback --passphrase '' --quick-add-uid "$(cat "$keys/a/fpr")" "KuickShare second user id" > "$keys/a2/uid.log" 2>&1
GNUPGHOME=$keys/a2 gpg --batch --armor --export "$(cat "$keys/a/fpr")" > "$keys/a2/pub.asc" 2>> "$keys/a2/uid.log"
check "the changed key has the fingerprint of key A" same "$(GNUPGHOME=$keys/a2 gpg --batch --show-keys --with-colons "$keys/a2/pub.asc" 2> /dev/null | awk -F: '$1 == "fpr" { print $10; exit }')" "$(cat "$keys/a/fpr")"
check "(and other bytes)" not cmp -s "$keys/a/pub.asc" "$keys/a2/pub.asc"
build_jobs
SIGNING_PUBKEY=$keys/a2/pub.asc
job_prepare
SIGNING_PUBKEY=$keys/a/pub.asc
check "prepare refuses a public key file with the published fingerprint and other bytes" rc_is 2
check "(the message says byte for byte)" out_has "byte for byte"
check "(nothing was written)" not test -e "$w/prepared/prepared.tar"
# the same, one job later: finish compares the site files with the bytes of its own public key file
job_prepare
job_check
job_sign_key a
SIGNING_PUBKEY=$keys/a2/pub.asc
job_finish
SIGNING_PUBKEY=$keys/a/pub.asc
check "finish refuses a public key file with the same fingerprint and other bytes than the site" rc_is 1
check "(the message says byte for byte)" out_has "byte for byte"
check "(no site was written)" not test -e "$w/signed/site.tar"
# what CONTRIBUTING.md (Releases) tells to do: put the new bytes on gh-pages by hand, then the release goes through
git clone -q "file://$origin" "$w/pubx"
git -C "$w/pubx" checkout -q gh-pages
sed -i "s|^GPGKey=.*|GPGKey=$(gpg --batch --dearmor < "$keys/a2/pub.asc" | base64 -w0)|" "$w/pubx/kuickshare.flatpakrepo" "$w/pubx/kuickshare.flatpakref"
git -C "$w/pubx" commit -q -a -m "The renewed key"
git -C "$w/pubx" push -q origin gh-pages
base_sha=$(git -C "$w/pubx" rev-parse HEAD)
SIGNING_PUBKEY=$keys/a2/pub.asc
build_jobs
job_sign a
SIGNING_PUBKEY=$keys/a/pub.asc
check "with the new bytes on gh-pages, prepare, sign and finish go through" rc_is 0
check "(and the site has the new bytes)" same "$(tar -xOf "$w/signed/site.tar" ./kuickshare.flatpakrepo | sed -n 's/^GPGKey=//p')" "$(gpg --batch --dearmor < "$keys/a2/pub.asc" | base64 -w0)"
end_case "same fingerprint, other key bytes: prepare and finish refuse until gh-pages carries the new bytes"

# ---- 6j. an empty variable is said to be empty ----
make_world 29
mkdir "$w/s"
run env -u GPG_KEY_ID GPG_KEY_B64= "$repo_root/build/flatpak/publish-repo.sh" "$w/s" "$SITE_URL"
check "publish-repo.sh refuses an empty GPG_KEY_B64" rc_fails
check "(and says it is empty or not set)" out_has "GPG_KEY_B64 is empty or not set"
run env -u GPG_KEY_B64 "$repo_root/build/flatpak/write-site-files.sh" "$w/s" "$SITE_URL"
check "write-site-files.sh refuses a GPG_KEY_B64 that is not set" rc_fails
check "(and says it is empty or not set)" out_has "GPG_KEY_B64 is empty or not set"
check "(nothing was written)" test -z "$(find "$w/s" -mindepth 1)"
build_jobs
job_check
job_unpack
run env FLATPAK_GPG_PRIVATE_KEY= "$rel/sign-flatpak-repo.sh" --sign "$w/signwork" "$w/signed-repo"
check "--sign refuses an empty secret" rc_is 2
check "(and says it is empty or not available)" out_has "is empty or not available"
check "(no scratch directory is left)" no_leftovers
end_case "empty GPG_KEY_B64 and empty secret: refused, and the message says empty"

# ---- 6k. dates of the new commits ----
snapshot_prepared() { rm -rf "$w/prepared.orig"; cp -a "$w/prepared" "$w/prepared.orig"; cp "$w/prepare.gho" "$w/prepare.gho.orig"; }
tamper_signed() { # <shell command run in the unpacked signed repository>: a compromised sign job
    rm -rf "$w/y"
    mkdir "$w/y"
    tar -xf "$w/signed-repo/signed-repo.tar" -C "$w/y"
    (cd "$w/y/repo" && eval "$1")
    tar -C "$w/y" -cf "$w/signed-repo/signed-repo.tar" repo
    sed -i '/^signed_sha256=/d' "$w/sign.gho"
    echo "signed_sha256=$(sha256_of "$w/signed-repo/signed-repo.tar")" >> "$w/sign.gho"
    rm -rf "$w/signed"
}
list_commit() { awk -F'\t' -v r="$1" '$1 == r { print $2 }' "$w/prepared.orig/sign-list.txt"; }

make_world 30
build_jobs
snapshot_prepared
app_ref=app/$app_id/x86_64/stable
app_commit=$(list_commit "$app_ref")
now=$(date +%s)
tamper_prepared "sed -i 's|^date=.*|date=$((now + 7200))|' $(objfile "$app_commit")"
job_check
check "--check refuses a new commit dated two hours ahead" rc_is 1
check "(the message says so)" out_has "is dated more than 3600s after now"
restore_prepared
tamper_prepared "sed -i 's|^date=.*|date=1000|' $(objfile "$app_commit")"
job_check
check "--check refuses a new commit older than the published head" rc_is 1
check "(the message says so)" out_has "is older than the published head"
restore_prepared
tamper_prepared "sed -i 's|^date=.*|date=$((now + 7200))|' $(objfile "$(list_commit appstream/x86_64)")"
job_check
check "--check refuses a new appstream commit dated two hours ahead" rc_is 1
check "(the message says so)" out_has "is dated more than"
restore_prepared
job_check
job_sign_key a
tamper_signed "sed -i 's|^date=.*|date=$((now + 7200))|' $(objfile "$app_commit")"
job_finish
check "finish refuses a signed commit dated two hours ahead" rc_is 1
check "(the message says so)" out_has "is dated more than 3600s after now"
# a build whose new commits are dated half an hour ahead (a commit object is its checksum, so it is built that way)
make_world 40
FAKE_OSTREE_DATE=$((now + 1800))
export FAKE_OSTREE_DATE
build_jobs
unset FAKE_OSTREE_DATE
job_check
check "--check accepts a new commit dated half an hour ahead (clock skew)" rc_is 0
end_case "commit dates: a new commit is not dated far ahead of now or before the head it continues, in --check and finish"

# ---- 6l. the appstream commits that prepare makes ----
make_world 31
build_jobs
snapshot_prepared
as1=$(list_commit appstream/x86_64)
as2=$(list_commit appstream2/x86_64)
job_sign
check "an honest run goes through, with appstream commits of the expected shape" rc_is 0
tamper_prepared "echo 'keys=ostree.collection-binding ostree.ref-binding xa.ref' >> $(objfile "$as1")"
job_check
check "--check refuses an appstream commit with one more metadata key" rc_is 1
check "(the message says so)" out_has "other metadata keys"
restore_prepared
tamper_prepared "echo 'keys=ostree.ref-binding ostree.ref-binding ostree.collection-binding' >> $(objfile "$as1")"
job_check
check "--check refuses an appstream commit with a key twice" rc_is 1
check "(the message says so)" out_has "other metadata keys"
restore_prepared
tamper_prepared "echo 'keys=ostree.ref-binding' >> $(objfile "$as2")"
job_check
check "--check refuses an appstream2 commit without the collection binding" rc_is 1
check "(the message says so)" out_has "other metadata keys"
restore_prepared
tamper_prepared "echo 'subject=Something else' >> $(objfile "$as2")"
job_check
check "--check refuses an appstream commit with another subject" rc_is 1
check "(the message says so)" out_has "another subject or a body"
restore_prepared
tamper_prepared "echo 'message=a body' >> $(objfile "$as1")"
job_check
check "--check refuses an appstream commit with a body" rc_is 1
check "(the message says so)" out_has "another subject or a body"
restore_prepared
job_check
job_sign_key a
tamper_signed "echo 'subject=Something else' >> $(objfile "$as1")"
job_finish
check "finish refuses a signed appstream commit with another subject" rc_is 1
check "(the message says so)" out_has "another subject or a body"
end_case "appstream commits: exact metadata keys (sorted, duplicates count), subject Update, no body, in --check and finish"

# ---- 6m. heads that did not change ----
make_world 32
add_published_ref
build_jobs
snapshot_prepared
tamper_prepared "echo '# changed' >> $(objfile "$extra_head")"
job_check
check "--check refuses an unchanged head whose commit file differs from gh-pages" rc_is 1
check "(the message says so)" out_has "differs from gh-pages"
restore_prepared
tamper_prepared "printf x >> $(objfile "$extra_head" | sed 's/commit$/commitmeta/')"
job_check
check "--check refuses an unchanged head whose signature file differs from gh-pages" rc_is 1
check "(the message says so)" out_has "differs from gh-pages"
restore_prepared
job_check
check "the honest repository is accepted" rc_is 0
end_case "unchanged heads: their commit and signature files are those of gh-pages"

# ---- 6n. the top of repo/ ----
make_world 33
build_jobs
snapshot_prepared
tamper_prepared "echo x > stray.txt"
job_check
check "--check refuses a file at the top of repo/ that ostree ignores" rc_is 1
check "(the message names it)" out_has "stray.txt"
restore_prepared
tamper_prepared "mkdir old-site"
job_check
check "--check refuses a directory at the top of repo/ that ostree does not know" rc_is 1
check "(the message says so)" out_has "entries at its top"
restore_prepared
job_sign
check "the honest run goes through (config objects refs summary... are allowed)" rc_is 0
end_case "repo/ has only the entries of an ostree repository at its top"

# ---- 6o. a gh-pages older than the newest published release, and the first publication ----
fake_release() { # <tag> <draft true|false> <name of the one asset, or - for none> [prerelease]: a release in the fake gh
    python3 -I - "$FAKE_GH_STATE" "$1" "$2" "$3" "${4:-}" << 'PY'
import json
import sys

path, tag, draft, asset = sys.argv[1:5]
prerelease = len(sys.argv) > 5 and sys.argv[5] == "prerelease"
with open(path) as f:
    state = json.load(f)
state["releases"] = [r for r in state["releases"] if r["tag_name"] != tag]
state["releases"].append({"id": 900 + len(state["releases"]), "tag_name": tag, "name": tag, "draft": draft == "true", "prerelease": prerelease, "body": "",
                          "assets": [] if asset == "-" else [{"id": 800, "name": asset, "size": 1, "state": "uploaded"}]})
with open(path, "w") as f:
    json.dump(state, f)
PY
}
make_world 34
build_jobs
check "prepare accepts a gh-pages when no release is published" rc_is 0
fake_release v1.2.2 false KuickShare-x86_64.flatpak
job_prepare
check "prepare accepts a gh-pages at the newest published release" rc_is 0
check "(and says which)" out_has "the newest published release is v1.2.2"
fake_release v1.2.4 false KuickShare-x86_64.flatpak
job_prepare
check "prepare refuses a gh-pages older than the newest published release" rc_is 1
check "(the message says it was rolled back)" out_has "rolled back or never updated"
check "(nothing was written)" not test -e "$w/prepared/prepared.tar"
fake_release v1.2.4 false -
job_prepare
check "prepare ignores a published release without files (made by hand, never on Pages)" rc_is 0
fake_release v1.2.4 true KuickShare-x86_64.flatpak
job_prepare
check "prepare ignores a draft" rc_is 0
fake_release v1.2.4 false KuickShare-x86_64.flatpak prerelease
job_prepare
check "prepare ignores a pre-release (a rolled-back release)" rc_is 0
fake_release v1.2.4 false KuickShare-x86_64.flatpak
# the old record of gh-pages is what a pusher writes: the subject of the head commit says it is current
git clone -q "file://$origin" "$w/pubx"
git -C "$w/pubx" checkout -q gh-pages
git -C "$w/pubx" commit -q --allow-empty -m "Flatpak repository for v1.2.4"
git -C "$w/pubx" push -q origin gh-pages
base_sha=$(git -C "$w/pubx" rev-parse HEAD)
build_jobs
check "prepare refuses a rolled-back gh-pages whose head commit says it is current" rc_is 1
check "(the version comes from the signed app: the message names it)" out_has "the app of gh-pages is at 1.2.2, but v1.2.4 is published"
fake_release v1.2.4 false -
job_prepare
check "(without the bundle on the release it is accepted again)" rc_is 0
# GH_TOKEN is for gh alone
: > "$FAKE_OSTREE_LOG"
: > "$FAKE_FLATPAK_LOG"
fake_release v1.2.2 false KuickShare-x86_64.flatpak
job_prepare
check "prepare lists the releases with the token" rc_is 0
check "(ostree never saw the token)" not file_has "$FAKE_OSTREE_LOG" "SAW GH_TOKEN"
check "(flatpak never saw it)" not file_has "$FAKE_FLATPAK_LOG" "SAW GH_TOKEN"
# the first publication: no gh-pages, so no release may be on Pages already
make_world 36
git -C "$origin" update-ref -d refs/heads/gh-pages
rm -rf "$w/commits" "$w/dist"
for a in $arches; do build_leg_empty "$a" stable "first 1.2.3"; done
fake_release v1.2.2 false KuickShare-x86_64.flatpak
job_prepare
check "prepare refuses a first publication when a release with the bundle exists" rc_is 1
check "(the message says gh-pages is gone)" out_has "there is no gh-pages, but v1.2.2 is published"
fake_release v1.2.2 false -
job_prepare
check "(a release without files does not stop the first publication)" rc_is 0
end_case "a gh-pages older than the newest published release (with files) is refused, a draft or a release without files is no anchor"

# ---- 6p. a published repository from the time of static deltas ----
# The real gh-pages has deltas/ and delta-indexes/ (names with a plus sign, as base64 names have). The release has none.
make_world 35
git clone -q "file://$origin" "$w/pubx"
git -C "$w/pubx" checkout -q gh-pages
mkdir -p "$w/pubx/repo/deltas/ab/cd+ef-gh_ij/0" "$w/pubx/repo/delta-indexes/ab"
echo x > "$w/pubx/repo/deltas/ab/cd+ef-gh_ij/superblock"
echo x > "$w/pubx/repo/deltas/ab/cd+ef-gh_ij/0/part"
echo x > "$w/pubx/repo/delta-indexes/ab/cd+ef.index"
git -C "$w/pubx" add -A
git -C "$w/pubx" commit -q -m "Static deltas of an earlier release"
git -C "$w/pubx" push -q origin gh-pages
base_sha=$(git -C "$w/pubx" rev-parse HEAD)
build_jobs
job_sign
check "a release goes through on a gh-pages that has static deltas and delta indexes" rc_is 0
check "(the site has neither)" test -z "$(tar -tf "$w/signed/site.tar" | grep -i delta)"
end_case "a base with static deltas and delta indexes (names with a plus sign): both are removed before anything checks the repository"

# ---- 6q. every file of the repository is an ostree file; the collection binding is empty ----
make_world 37
build_jobs
snapshot_prepared
as1=$(list_commit appstream/x86_64)
for stray in "mkdir -p state && echo x > state/stray" "mkdir -p extensions && echo x > extensions/stray" "mkdir -p objects/ab && echo x > objects/ab/stray.txt" "mkdir -p summaries && echo x > summaries/stray"; do
    tamper_prepared "$stray"
    job_check
    check "--check refuses a file that is no ostree file: $stray" rc_is 1
    check "(the message says so)" out_has "not the files of an ostree repository"
    restore_prepared
done
tamper_prepared "echo 'collection=org.example.Collection' >> $(objfile "$as1")"
job_check
check "--check refuses an appstream commit bound to a collection" rc_is 1
check "(the message says so)" out_has "bound to a collection"
restore_prepared
job_sign
check "the honest run goes through the same checks, in --check and in finish" rc_is 0
end_case "files of the repository: only ostree objects, refs, summary files and the config; the collection binding of an appstream commit is empty"

# ---- 6u. only the app ref is exported, listed and signed ----
make_world 43
rm -rf "$w/pages" "$w/commits-ext"
git clone -q --depth 1 --branch gh-pages "file://$origin" "$w/pages"
ostree --repo="$w/pages/repo" fake-commit "app/$app_id/x86_64/stable" "built 1.2.3" > /dev/null
ostree --repo="$w/pages/repo" fake-commit "runtime/$app_id.Debug/x86_64/stable" "built debug 1.2.3" > /dev/null
ostree --repo="$w/pages/repo" fake-commit "runtime/$app_id.Locale/x86_64/stable" "built locale 1.2.3" > /dev/null
run "$rel/export-flatpak-commits.sh" "$w/pages" "$w/commits-ext"
check "export ignores a built Debug extension and a built Locale: exit 0" rc_is 0
check "(it lists only the app ref)" same "$(cut -f1 "$w/commits-ext/refs.txt" | tr '\n' ' ')" "base app/$app_id/x86_64/stable "
check "(the Debug extension is not in the exported repository)" not test -e "$w/commits-ext/repo/refs/heads/runtime/$app_id.Debug/x86_64/stable"
check "(nor the Locale)" not test -e "$w/commits-ext/repo/refs/heads/runtime/$app_id.Locale/x86_64/stable"
rm -rf "$w/pages" "$w/commits-ext"
build_jobs
job_sign
check "an honest run goes through" rc_is 0
mkdir "$w/keep"
cp -a "$w/checked" "$w/signed-repo" "$w/check.gho" "$w/sign.gho" "$w/keep/"
# a refs.txt that lists a runtime ref as well (the hash of the crafted file is the one every job is given)
cp "$w/commits/x86_64/refs.txt" "$w/refs.honest"
printf 'runtime/org.kde.Platform/x86_64/6.11\t%s\t-\n' "$(printf runtime | sha256sum | cut -d' ' -f1)" >> "$w/commits/x86_64/refs.txt"
job_check
check "--check refuses a refs.txt with a runtime ref" rc_is 2
check "(the message names the only ref)" out_has "is not app/$app_id/x86_64/stable"
rm -rf "$w/checked" "$w/signed-repo" "$w/signwork"
cp -a "$w/keep/checked" "$w/keep/signed-repo" "$w/"
cp "$w/keep/check.gho" "$w/keep/sign.gho" "$w/"
job_unpack
check "--unpack refuses it" rc_is 2
check "(nothing was extracted)" not test -e "$w/signwork"
job_finish
check "finish refuses it" rc_is 2
check "(the message says so)" out_has "is not app/$app_id/x86_64/stable"
rm -rf "$w/x"
mkdir "$w/x"
tar -xf "$w/commits/x86_64/flatpak-commits.tar" -C "$w/x"
cp "$w/commits/x86_64/refs.txt" "$w/x/refs.txt"
tar -C "$w/x" -cf "$w/commits/x86_64/flatpak-commits.tar" repo refs.txt
job_prepare
check "prepare refuses it" rc_is 2
check "(the message says so)" out_has "is not app/$app_id/x86_64/stable"
end_case "only the app ref: export ignores a built Debug extension and Locale; a refs.txt with a runtime ref exits 2 in prepare, check, unpack and finish"

# ---- 6v. a published ref that is neither the app, an appstream ref nor a legacy Locale or Debug head ----
make_world 44
git clone -q "file://$origin" "$w/pubp"
git -C "$w/pubp" checkout -q gh-pages
ostree --repo="$w/pubp/repo" fake-commit "runtime/org.kde.Platform/x86_64/6.11" "a runtime" > /dev/null
flatpak build-sign --gpg-sign="$(cat "$keys/a/fpr")" --gpg-homedir="$keys/a" --runtime "$w/pubp/repo" org.kde.Platform 6.11
GNUPGHOME=$keys/a GPG_KEY_ID=$(cat "$keys/a/fpr") "$repo_root/build/flatpak/publish-repo.sh" "$w/pubp" "$SITE_URL"
git -C "$w/pubp" add -A
git -C "$w/pubp" commit -q -m "A runtime head, signed"
git -C "$w/pubp" push -q origin gh-pages
base_sha=$(git -C "$w/pubp" rev-parse HEAD)
build_jobs
check "prepare accepts the signed gh-pages (the refusal is the job of --check)" rc_is 0
job_check
check "--check refuses a published runtime head" rc_is 1
check "(the message says so)" out_has "not the files of an ostree repository"
check "(the Platform head is the one listed)" out_has "refs/heads/runtime/org.kde.Platform/x86_64/6.11"
end_case "a published runtime/org.kde.Platform head is refused (the legacy Locale and Debug heads, which every other case publishes, are the only allowed exceptions)"

# ---- 6w. object size guard ----
make_world 45
build_jobs
snapshot_prepared
big=objects/ab/$(printf 'a%.0s' $(seq 62)).filez
tamper_prepared "mkdir -p objects/ab && truncate -s 101M $big"
job_check
check "--check refuses an object over 100 MiB" rc_is 1
check "(the message says so)" out_has "over 100 MiB"
rm -rf "$w/x"
restore_prepared
tamper_prepared "mkdir -p objects/ab && truncate -s 100M $big"
job_check
check "(one of exactly 100 MiB passes the guard)" rc_is 0
rm -rf "$w/x"
restore_prepared
job_check
check "the honest run is checked again" rc_is 0
rm -rf "$w/y"
mkdir "$w/y"
tar -xf "$w/checked/checked-repo.tar" -C "$w/y"
mkdir -p "$w/y/repo/objects/ab"
truncate -s 101M "$w/y/repo/$big"
tar -C "$w/y" -cf "$w/checked/checked-repo.tar" repo
rm -rf "$w/y" "$w/signwork"
unpack_pinned "$(sha256_of "$w/checked/checked-repo.tar")" "$(out_of "$w/prepare.gho" signlist_sha256)"
check "unpack refuses it too" rc_is 1
check "(the message says so)" out_has "over 100 MiB"
check "(nothing was extracted)" not test -e "$w/signwork"
end_case "object size guard: a 101 MiB file in the repository fails --check and --unpack, 100 MiB passes"

# ---- 6b. prepare: the keyless job that finishes the repository unsigned ----
make_world 20
build_jobs
job_prepare
check "prepare exits 0" rc_is 0
check "(and leaves no scratch directory behind)" no_leftovers
check "it writes the prepared site and the list" test -s "$w/prepared/prepared.tar" -a -s "$w/prepared/sign-list.txt"
check "it reports the hashes and the base" file_has "$w/prepare.gho" "^prepared_sha256=$(sha256_of "$w/prepared/prepared.tar")$"
check "(the hash of the list too)" file_has "$w/prepare.gho" "^signlist_sha256=$(sha256_of "$w/prepared/sign-list.txt")$"
check "(and the base)" file_has "$w/prepare.gho" "^base_sha=$base_sha$"
check "the list has the app ref of each arch and the appstream refs of both, not the legacy Locale ref" same "$(cut -f1 "$w/prepared/sign-list.txt" | tr '\n' ' ')" "app/$app_id/aarch64/stable app/$app_id/x86_64/stable appstream/aarch64 appstream/x86_64 appstream2/aarch64 appstream2/x86_64 "
check "the commits of the build are the listed ones" same "$(grep -c "^app/.*	$(awk -F'\t' '$1 ~ /^app\// { print $2 }' "$w/commits/x86_64/refs.txt")$" "$w/prepared/sign-list.txt")" 1
check "the prepared site has the repository and the files users add it with" prepared_has "site/repo/summary"
check "(the .flatpakref too)" prepared_has "site/kuickshare.flatpakref"
check "the git metadata of the clone is not in it" not prepared_has "site/.git/HEAD"
check "the summary is not signed yet" not prepared_has "site/repo/summary.sig"
check "the .flatpakrepo names the default branch" same "$(prepared_file site/kuickshare.flatpakrepo | sed -n 's/^DefaultBranch=//p')" stable
check "the .flatpakref has the branch and the fields of the .flatpakrepo" same "$(for k in Branch Homepage Comment Description Icon; do prepared_file site/kuickshare.flatpakref | sed -n "s/^$k=//p"; done)" "$(for k in Branch Homepage Comment Description Icon; do if [ "$k" = Branch ]; then echo stable; else prepared_file site/kuickshare.flatpakrepo | sed -n "s/^$k=//p"; fi; done)"
check "the new commits are not signed" not prepared_has "site/repo/objects/$(awk -F'\t' '$1 ~ /^app\// { print $2 }' "$w/commits/x86_64/refs.txt").commitmeta"
check "the GPGKey is byte-identical to the published one" same "$(prepared_file site/kuickshare.flatpakrepo | sed -n 's/^GPGKey=//p')" "$(sed -n 's/^GPGKey=//p' "$site/kuickshare.flatpakrepo")"
check "(the log says so)" out_has "the GPGKey is the published one"
# a secret in the environment: refused before anything is read
use_secret a
rm -rf "$w/prepared"
run "$rel/prepare-flatpak-repo.sh" "$w/commits" "$w/prepared"
drop_secret
check "prepare refuses to run with the secret in its environment" rc_is 2
check "(the message says so)" out_has "must run without the secret"
check "(nothing was written)" not test -e "$w/prepared/prepared.tar"
check "(no scratch directory is left)" no_leftovers
# changed inputs
job_prepare
saved=$EXPECT_COMMITS_SHA256_X86_64
EXPECT_COMMITS_SHA256_X86_64=$zero64
run env GITHUB_OUTPUT="$w/prepare.gho" "$rel/prepare-flatpak-repo.sh" "$w/commits" "$w/prepared2"
check "prepare refuses commits that are not the ones the build job reported" rc_is 1
EXPECT_COMMITS_SHA256_X86_64=$saved
EXPECT_REFS_SHA256_X86_64=$zero64
run env GITHUB_OUTPUT="$w/prepare.gho" "$rel/prepare-flatpak-repo.sh" "$w/commits" "$w/prepared2"
check "prepare refuses a refs.txt that is not the one the build job reported" rc_is 1
check "(the message names it)" out_has "the refs.txt of the x86_64 build"
EXPECT_REFS_SHA256_X86_64=$(sha256_of "$w/commits/x86_64/refs.txt")
mkdir -p "$w/evil" "$w/commits-evil/x86_64"
cp -a "$w/commits/aarch64" "$w/commits-evil/aarch64"
tar -xf "$w/commits/x86_64/flatpak-commits.tar" -C "$w/evil"
ln -s /etc/passwd "$w/evil/repo/objects/link"
tar -C "$w/evil" -cf "$w/commits-evil/x86_64/flatpak-commits.tar" repo refs.txt
EXPECT_COMMITS_SHA256_X86_64=$(sha256_of "$w/commits-evil/x86_64/flatpak-commits.tar")
run env GITHUB_OUTPUT="$w/prepare.gho" "$rel/prepare-flatpak-repo.sh" "$w/commits-evil" "$w/prepared2"
check "prepare refuses a commits archive with a symlink" rc_is 2
check "(the message says plain files)" out_has "not a plain file"
rm -f "$w/evil/repo/objects/link"
echo surprise > "$w/evil/notes.txt"
tar -C "$w/evil" -cf "$w/commits-evil/x86_64/flatpak-commits.tar" repo refs.txt notes.txt
EXPECT_COMMITS_SHA256_X86_64=$(sha256_of "$w/commits-evil/x86_64/flatpak-commits.tar")
run env GITHUB_OUTPUT="$w/prepare.gho" "$rel/prepare-flatpak-repo.sh" "$w/commits-evil" "$w/prepared2"
check "prepare refuses a commits archive with other files" rc_is 2
check "(no scratch directory is left)" no_leftovers
EXPECT_COMMITS_SHA256_X86_64=$saved
export EXPECT_COMMITS_SHA256_X86_64 EXPECT_REFS_SHA256_X86_64
SIGNING_PUBKEY=$keys/b/pub.asc
job_prepare
SIGNING_PUBKEY=$keys/a/pub.asc
check "prepare refuses a published GPGKey that is not the key of the public key file" rc_is 2
check "(the message says clients would stop updating)" out_has "installed clients would stop updating"
check "(nothing was written)" not test -e "$w/prepared/prepared.tar"
with_sha 0000000000000000000000000000000000000001 job_prepare
check "prepare refuses a checkout that is not the commit of the run" rc_is 1
git clone -q "file://$origin" "$w/other"
git -C "$w/other" checkout -q gh-pages
echo other > "$w/other/other.txt"
git -C "$w/other" add -A
git -C "$w/other" commit -q -m "Another release"
git -C "$w/other" push -q origin gh-pages
job_prepare
check "prepare refuses when gh-pages moved after the build (stale base)" rc_is 3
check "(no scratch directory is left)" no_leftovers
# the first release: no gh-pages yet, so the GPGKey is made from the public key file
make_world 21
git -C "$origin" update-ref -d refs/heads/gh-pages
rm -rf "$w/commits" "$w/dist"
for a in $arches; do build_leg_empty "$a" stable "first 1.2.3"; done
job_prepare
check "prepare accepts the first release" rc_is 0
check "(and reports no base)" file_has "$w/prepare.gho" "^base_sha=-$"
check "(it says the GPGKey is made from the public key file)" out_has "there was no published .flatpakrepo"
check "the GPGKey is the key of the public key file" same "$(prepared_file site/kuickshare.flatpakrepo | sed -n 's/^GPGKey=//p' | base64 -d | gpg --batch --show-keys --with-colons 2> /dev/null | awk -F: '$1 == "fpr" { print $10; exit }')" "$(cat "$keys/a/fpr")"
check "(and the .flatpakref has it too)" same "$(prepared_file site/kuickshare.flatpakref | sed -n 's/^GPGKey=//p')" "$(prepared_file site/kuickshare.flatpakrepo | sed -n 's/^GPGKey=//p')"
end_case "prepare: unsigned site and list, hashes, GPGKey kept; refuses the secret, wrong hashes, links, other files, another key, stale base"

# ---- 6c. the secret reaches nothing but the sign step; tampered inputs are refused ----
make_world 22
build_jobs
cp -a "$w/prepared" "$w/prepared.orig"
cp "$w/prepare.gho" "$w/prepare.gho.orig"
restore_prepared() { rm -rf "$w/prepared"; cp -a "$w/prepared.orig" "$w/prepared"; cp "$w/prepare.gho.orig" "$w/prepare.gho"; }
rehash_prepared() { # a compromised prepare job would report the hashes of what it made
    sed -i '/^prepared_sha256=/d; /^signlist_sha256=/d' "$w/prepare.gho"
    { echo "prepared_sha256=$(sha256_of "$w/prepared/prepared.tar")"; echo "signlist_sha256=$(sha256_of "$w/prepared/sign-list.txt")"; } >> "$w/prepare.gho"
}
unpack_prepared() { rm -rf "$w/x"; mkdir "$w/x"; tar -xf "$w/prepared.orig/prepared.tar" -C "$w/x"; }
pack_prepared() { tar -C "$w/x" -cf "$w/prepared/prepared.tar" site; }
app_ref=app/$app_id/x86_64/stable
app_commit=$(awk -F'\t' -v r="$app_ref" '$1 == r { print $2 }' "$w/commits/x86_64/refs.txt")
old_commit=$(awk -F'\t' -v r="$app_ref" '$1 == r { print $3 }' "$w/commits/x86_64/refs.txt") # the published app head: another commit of the repository

# the secret in the environment of the steps that read data of other jobs
use_secret a
job_check
drop_secret
check "--check refuses to run with the secret in its environment" rc_is 2
check "(the message says so)" out_has "must run without the secret"
check "(nothing was written)" not test -e "$w/checked/checked-repo.tar"

# no child process of the sign step sees the secret, and the step does what it should and no more
rt=$work/shim
mkdir -p "$rt/bin"
for t in flatpak gpg ostree git; do
    real=$(command -v "$t")
    # shellcheck disable=SC2016 # the shim expands its own variables
    printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\nprintenv FLATPAK_GPG_PRIVATE_KEY >> "%s/seen" || true\nexec %s "$@"\n' "$t" "$rt" "$rt" "$real" > "$rt/bin/$t"
    chmod +x "$rt/bin/$t"
done
with_shims() { saved_path=$PATH; PATH=$rt/bin:$PATH; export PATH; "$@"; PATH=$saved_path; export PATH; }
: > "$rt/seen"
: > "$rt/calls"
with_shims job_check
check "--check passes" rc_is 0
: > "$rt/seen"
: > "$rt/calls"
with_shims job_sign_key
check "--sign works" rc_is 0
check "the secret was seen by no child process" same "$(wc -c < "$rt/seen")" 0
for t in flatpak gpg ostree; do
    check "(the shim of $t was called: the check proves something)" test "$(grep -c "^$t " "$rt/calls")" -gt 0
done
check "the key was imported" file_has "$rt/calls" "^gpg .*--import"
check "the commits were signed with ostree gpg-sign" file_has "$rt/calls" "^ostree .*gpg-sign"
check "the summary was signed without appstream data" file_has "$rt/calls" "^flatpak build-update-repo --no-update-appstream --gpg-sign="
check "no static delta" not file_has "$rt/calls" "generate-static-deltas"
check "no prune" not file_has "$rt/calls" "prune"
check "no commit was made or pulled from the build" not file_has "$rt/calls" "build-commit-from\\|pull-local\\|fake-commit"
check "no git, no network in the step with the key" not file_has "$rt/calls" "^git "
check "(no keyring is left)" no_leftovers
use_secret a
job_finish
drop_secret
check "finish refuses to run with the secret in its environment" rc_is 2
check "(the message says so)" out_has "must run without the secret"
job_finish
check "finish accepts what sign made" rc_is 0
cp -a "$w/signed-repo" "$w/signed-repo.orig"
cp "$w/sign.gho" "$w/sign.gho.orig"

# a tampered prepared site or sign list
job_check
check "the untouched files pass the checks" rc_is 0
unpack_prepared
echo surprise > "$w/x/site/evil.txt"
pack_prepared
job_check
check "sign refuses a prepared site that is not the one prepare reported" rc_is 1
check "(the message says so)" out_has "not the one the earlier job produced"
check "(nothing was written)" not test -e "$w/checked/checked-repo.tar"
unpack_prepared
ln -s /etc/passwd "$w/x/site/repo/objects/link"
pack_prepared
rehash_prepared
job_check
check "sign refuses a prepared site with a symlink, whatever hash prepare reported" rc_is 2
check "(the message says plain files)" out_has "not a plain file"
restore_prepared
unpack_prepared
printf '%s\n' "$old_commit" > "$w/x/site/repo/refs/heads/$app_ref"
pack_prepared
rehash_prepared
job_check
check "sign refuses a repository whose listed ref is not at the listed commit" rc_is 1
check "(the message names the ref)" out_has "is not at the listed commit"
restore_prepared
echo "app/other.app/x86_64/stable	$app_commit" >> "$w/prepared/sign-list.txt"
job_check
check "sign refuses a sign list that is not the one prepare reported" rc_is 1
rehash_prepared
job_check
check "sign refuses a sign list with a ref that is not in refs.txt" rc_is 2
check "(the message says so)" out_has "bad ref"
restore_prepared
awk -F'\t' -v r="$app_ref" -v c="$old_commit" 'BEGIN { OFS = "\t" } $1 == r { $2 = c } { print }' "$w/prepared.orig/sign-list.txt" > "$w/prepared/sign-list.txt"
rehash_prepared
job_check
check "sign refuses a sign list with another commit than the build made" rc_is 2
check "(the message says so)" out_has "another commit than the build made"
restore_prepared
grep -v "^$app_ref" "$w/prepared.orig/sign-list.txt" > "$w/prepared/sign-list.txt"
rehash_prepared
job_check
check "sign refuses a sign list that lacks a ref of the build" rc_is 2
check "(the message says so)" out_has "of the build is not on it"
restore_prepared
sed -i 's/^base_sha=.*/base_sha=0000000000000000000000000000000000000001/' "$w/prepare.gho"
job_check
check "sign refuses a base that is not the one refs.txt records" rc_is 2
restore_prepared
job_check
EXPECT_REFS_SHA256_X86_64=$zero64
run "$rel/sign-flatpak-repo.sh" --check "$w/prepared/prepared.tar" "$w/prepared/sign-list.txt" "$w/commits" "$w/checked"
check "sign refuses a refs.txt that is not the one the build job reported" rc_is 1

# a signed repository that is not the prepared one plus signatures
job_check
job_sign_key
restore_signed() { rm -rf "$w/signed-repo"; cp -a "$w/signed-repo.orig" "$w/signed-repo"; cp "$w/sign.gho.orig" "$w/sign.gho"; }
rehash_signed() { sed -i '/^signed_sha256=/d' "$w/sign.gho"; echo "signed_sha256=$(sha256_of "$w/signed-repo/signed-repo.tar")" >> "$w/sign.gho"; }
unpack_signed() { rm -rf "$w/y"; mkdir "$w/y"; tar -xf "$w/signed-repo.orig/signed-repo.tar" -C "$w/y"; }
pack_signed() { tar -C "$w/y" -cf "$w/signed-repo/signed-repo.tar" repo; rehash_signed; }
restore_signed
job_finish
check "finish accepts the signed repository" rc_is 0
unpack_signed
echo surprise >> "$w/y/repo/refs/heads/$app_ref"
tar -C "$w/y" -cf "$w/signed-repo/signed-repo.tar" repo
job_finish
check "finish refuses a signed repository that is not the one sign reported" rc_is 1
check "(the message says so)" out_has "not the one the earlier job produced"
restore_signed
unpack_signed
mkdir -p "$w/y/repo/refs/heads/app/evil.app/x86_64"
printf '%s\n' "$app_commit" > "$w/y/repo/refs/heads/app/evil.app/x86_64/stable"
pack_signed
job_finish
check "finish refuses an extra ref" rc_is 1
check "(the message says so)" out_has "other refs or commits"
restore_signed
unpack_signed
printf '%s\n' "$old_commit" > "$w/y/repo/refs/heads/$app_ref"
pack_signed
job_finish
check "finish refuses a ref moved to another commit" rc_is 1
check "(the message says so)" out_has "other refs or commits"
restore_signed
unpack_signed
echo "<script>alert(1)</script>" > "$w/y/repo/evil.html"
pack_signed
job_finish
check "finish refuses a stray file in the repository" rc_is 1
check "(the message names the file)" out_has "evil.html"
restore_signed
unpack_signed
obj=$w/y/repo/objects/$(printf '%s' "$app_commit" | cut -c1-2)/${app_commit#??}.commit
echo changed >> "$obj"
pack_signed
job_finish
check "finish refuses a changed object" rc_is 1
check "(the message says so)" out_has "differs from the prepared one"
for legacy in Locale Debug; do
    restore_signed
    unpack_signed
    legacy_commit=$(cat "$w/y/repo/refs/heads/runtime/$app_id.$legacy/x86_64/stable")
    echo changed >> "$w/y/repo/objects/$(printf '%s' "$legacy_commit" | cut -c1-2)/${legacy_commit#??}.commit"
    pack_signed
    job_finish
    check "finish refuses a changed legacy $legacy head" rc_is 1
    check "(the message says it differs from gh-pages)" out_has "differs from gh-pages"
done
restore_signed
unpack_signed
rm "$w/y/repo/objects/$(printf '%s' "$app_commit" | cut -c1-2)/${app_commit#??}.commitmeta"
pack_signed
job_finish
check "finish refuses a listed commit that is not signed" rc_fails
check "(the client check says so)" out_has "not signed by a key"
restore_signed
unpack_signed
rm "$w/y/repo/summary.sig"
pack_signed
job_finish
check "finish refuses an unsigned summary" rc_fails
restore_signed
unpack_signed
astream=$(cat "$w/y/repo/refs/heads/appstream/x86_64")
rm "$w/y/repo/objects/$(printf '%s' "$astream" | cut -c1-2)/${astream#??}.commitmeta"
pack_signed
job_finish
check "finish refuses an appstream commit that is not signed (Flatpak itself does not notice)" rc_fails
check "(the pull with signature checks says so)" out_has "not signed by a key"
restore_signed
unpack_signed
ln -s /etc/passwd "$w/y/repo/link"
pack_signed
job_finish
check "finish refuses a symlink in the signed repository" rc_is 2
check "(the message says plain files)" out_has "not a plain file"
restore_signed
unpack_prepared
printf '[Flatpak Repo]\nGPGKey=%s\n' "$(gpg --batch --dearmor < "$keys/b/pub.asc" | base64 -w0)" > "$w/x/site/kuickshare.flatpakrepo"
pack_prepared
rehash_prepared
job_finish
check "finish refuses a GPGKey that is not the key of the public key file" rc_is 1
check "(the message says so)" out_has "byte for byte"
restore_prepared
unpack_prepared
k=$({ gpg --batch --dearmor < "$keys/a/pub.asc"; printf '\250\003PGP'; } | base64 -w0)
sed -i "s|^GPGKey=.*|GPGKey=$k|" "$w/x/site/kuickshare.flatpakrepo" "$w/x/site/kuickshare.flatpakref"
pack_prepared
rehash_prepared
job_finish
check "finish refuses the same key with other bytes (an extra marker packet)" rc_is 1
check "(the message says so)" out_has "byte for byte"
restore_prepared
job_finish
check "and accepts everything again once the files are the real ones" rc_is 0
end_case "split signing: the secret reaches only the sign step; tampered prepared site, sign list, refs, signed repository, stray file, object, signature and key are refused"

# ---- 6r. check-flatpak and sign-flatpak share only the check's output ----
make_world 38
build_jobs
job_check
check "the check passes" rc_is 0
check "(it reports the hash of the checked repository)" test -n "$(out_of "$w/check.gho" checked_sha256)"
check "(its copy of the sign list is the one prepare made)" same "$(sha256_of "$w/checked/sign-list.txt")" "$(out_of "$w/prepare.gho" signlist_sha256)"
cp -a "$w/checked" "$w/checked.orig"
cp "$w/check.gho" "$w/check.gho.orig"
orig_pin=$(out_of "$w/check.gho" checked_sha256)
list_pin=$(out_of "$w/prepare.gho" signlist_sha256)
refs_pin=$(sha256_of "$w/commits/x86_64/refs.txt")
heads_pin=$(out_of "$w/prepare.gho" heads_sha256)
rt=$work/shim3
mkdir -p "$rt/bin"
for t in flatpak gpg ostree git curl tar; do
    real=$(command -v "$t")
    # shellcheck disable=SC2016 # the shim expands its own variables
    printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\nexec %s "$@"\n' "$t" "$rt" "$real" > "$rt/bin/$t"
    chmod +x "$rt/bin/$t"
done
# The sign job has the files and hashes named above and nothing else: no prepared site, no commits archive, no gh-pages.
mv "$w/prepared" "$w/prepared.away"
mv "$w/commits/x86_64/flatpak-commits.tar" "$w/flatpak-commits.tar.away"
saved_remote=$PAGES_REMOTE
PAGES_REMOTE=file://$w/no-such-remote.git
export PAGES_REMOTE
: > "$rt/calls"
with_shims job_unpack
check "unpack works from the check's archive, refs.txt and the three hashes, with no remote and no prepared site" rc_is 0
check "(the repository is unpacked)" test -d "$w/signwork/repo/objects"
check "(and the sign list)" test -s "$w/signwork/sign-list.txt"
check "(the shim of tar was called: the check proves something)" file_has "$rt/calls" "^tar "
check "unpack ran no ostree, flatpak, gpg, git or curl" not file_has "$rt/calls" "^\\(ostree\\|flatpak\\|gpg\\|git\\|curl\\) "
check "(no keyring is left)" no_leftovers
: > "$rt/calls"
with_shims job_sign_step
check "the step with the secret works on the same files and the same absence" rc_is 0
check "it called ostree rev-parse and gpg-sign, once per listed ref each" same "$(grep -c '^ostree .* \(rev-parse\|gpg-sign\) ' "$rt/calls")" "$(($(wc -l < "$w/checked/sign-list.txt") * 2))"
check "(and the summary signing)" file_has "$rt/calls" "^flatpak build-update-repo --no-update-appstream --gpg-sign="
check "(and the key import)" file_has "$rt/calls" "^gpg .*--import"
check "and nothing else: no git, no network, no check of the repository" not grep -Evq '^(ostree --repo=[^ ]+ (rev-parse|gpg-sign) |flatpak build-update-repo --no-update-appstream --gpg-sign=|gpg |tar )' "$rt/calls"
check "(no keyring is left)" no_leftovers
PAGES_REMOTE=$saved_remote
export PAGES_REMOTE
mv "$w/prepared.away" "$w/prepared"
mv "$w/flatpak-commits.tar.away" "$w/commits/x86_64/flatpak-commits.tar"
job_finish
check "finish, pinned to prepare and sign as before, accepts what the sign job made" rc_is 0

# a checked repository or sign list replaced after the check: the pins are the outputs of the check job
rm -rf "$w/y"
mkdir "$w/y"
tar -xf "$w/checked.orig/checked-repo.tar" -C "$w/y"
echo evil > "$w/y/repo/evil.txt"
tar -C "$w/y" -cf "$w/checked/checked-repo.tar" repo
: > "$rt/calls"
rm -rf "$w/signwork"
with_shims unpack_pinned "$orig_pin" "$list_pin"
check "unpack refuses a checked repository that is not the one the check reported (the record re-hashed, the pin not)" rc_is 1
check "(the message says so)" out_has "not the one the earlier job produced"
check "(it failed before tar read the archive)" not file_has "$rt/calls" "^tar "
check "(nothing was extracted)" not test -e "$w/signwork"
cp "$w/checked.orig/checked-repo.tar" "$w/checked/checked-repo.tar"
echo "app/other.app/x86_64/stable	$(awk -F'\t' 'NR == 1 { print $2 }' "$w/checked/sign-list.txt")" >> "$w/checked/sign-list.txt"
unpack_pinned "$orig_pin" "$list_pin"
check "unpack refuses a sign list that is not the one the check reported" rc_is 1
check "(nothing was extracted)" not test -e "$w/signwork"
cp "$w/checked.orig/sign-list.txt" "$w/checked/sign-list.txt"

# the artifact of prepare given to unpack
: > "$rt/calls"
with_shims sign_side EXPECT_CHECKED_SHA256="$orig_pin" EXPECT_SIGNLIST_SHA256="$list_pin" EXPECT_REFS_SHA256_X86_64="$refs_pin" EXPECT_HEADS_SHA256="$heads_pin" "$rel/sign-flatpak-repo.sh" --unpack "$w/prepared/prepared.tar" "$w/prepared/sign-list.txt" "$w/commits" "$w/signwork"
check "unpack refuses the prepared site in place of the checked repository" rc_is 1
check "(the message says so)" out_has "not the one the earlier job produced"
check "(nothing was extracted)" not test -e "$w/signwork"
sign_side EXPECT_CHECKED_SHA256="$(sha256_of "$w/prepared/prepared.tar")" EXPECT_SIGNLIST_SHA256="$list_pin" EXPECT_REFS_SHA256_X86_64="$refs_pin" EXPECT_HEADS_SHA256="$heads_pin" "$rel/sign-flatpak-repo.sh" --unpack "$w/prepared/prepared.tar" "$w/prepared/sign-list.txt" "$w/commits" "$w/signwork"
check "unpack refuses the prepared site even under its own hash (it holds site/, not repo/)" rc_is 2
check "(the message names the folder)" out_has "other than repo/"
check "(nothing was extracted)" not test -e "$w/signwork"

# a pin that is empty, not set or not a hash
unpack_pinned "" "$list_pin"
check "unpack refuses an empty pin of the checked repository" rc_is 2
check "(nothing was extracted)" not test -e "$w/signwork"
unpack_pinned "$orig_pin" ""
check "unpack refuses an empty pin of the sign list" rc_is 2
check "(nothing was extracted)" not test -e "$w/signwork"
sign_side -u EXPECT_CHECKED_SHA256 -u EXPECT_SIGNLIST_SHA256 -u EXPECT_REFS_SHA256_X86_64 -u EXPECT_HEADS_SHA256 "$rel/sign-flatpak-repo.sh" --unpack "$w/checked/checked-repo.tar" "$w/checked/sign-list.txt" "$w/commits" "$w/signwork"
check "unpack refuses pins that are not set" rc_is 2
check "(nothing was extracted)" not test -e "$w/signwork"
unpack_pinned "$orig_pin" "$list_pin" ""
check "unpack refuses an empty pin of refs.txt" rc_is 2
check "(nothing was extracted)" not test -e "$w/signwork"
unpack_pinned "$orig_pin" "$list_pin" "$refs_pin" ""
check "unpack refuses an empty pin of the heads" rc_is 2
check "(nothing was extracted)" not test -e "$w/signwork"
unpack_pinned "not-a-hash" "$list_pin"
check "unpack refuses a pin that is not a hash" rc_is 2
check "(nothing was extracted)" not test -e "$w/signwork"
unpack_pinned "$orig_pin" "$list_pin" "$orig_pin"
check "unpack refuses a refs.txt that is not the one the build reported" rc_is 1
check "(the message says so)" out_has "not the one the earlier job produced"
check "(nothing was extracted)" not test -e "$w/signwork"

# a compromised check job: it writes what it likes and reports the hash of it, but the pins of the sign list and refs.txt are
# those of prepare and build, and the key never signs a commit that is not the build's
refused_unpack() { # <what> <exit code> <message>: the tree in $w/y goes back as the archive of the check, with its new hash
    tar -C "$w/y" -cf "$w/checked/checked-repo.tar" repo
    unpack_pinned "$(sha256_of "$w/checked/checked-repo.tar")" "$list_pin"
    check "unpack refuses $1" rc_is "$2"
    check "(the message says so)" out_has "$3"
    check "(nothing was extracted)" not test -e "$w/signwork"
}
fresh_y() { rm -rf "$w/y"; mkdir "$w/y"; tar -xf "$w/checked.orig/checked-repo.tar" -C "$w/y"; }
app_ref=app/$app_id/x86_64/stable
app_c=$(awk -F'\t' -v r="$app_ref" '$1 == r { print $2 }' "$w/commits/x86_64/refs.txt")
old_c=$(awk -F'\t' -v r="$app_ref" '$1 == r { print $3 }' "$w/commits/x86_64/refs.txt")
evil_c=$(printf evil | sha256sum | cut -d' ' -f1)
fresh_y
awk -F'\t' -v c="$app_c" -v e="$evil_c" 'BEGIN { OFS = "\t" } $2 == c { $2 = e } { print }' "$w/checked.orig/sign-list.txt" > "$w/checked/sign-list.txt"
refused_unpack "a sign list of its own, with the hash of its archive (the pin of the list is prepare's)" 1 "not the one the earlier job produced"
cp "$w/checked.orig/sign-list.txt" "$w/checked/sign-list.txt"
fresh_y
printf '%s\n' "$old_c" > "$w/y/repo/refs/heads/$app_ref"
refused_unpack "a ref that points to another commit than the listed one" 1 "not the ones prepare-flatpak made"
fresh_y
echo '# changed' >> "$w/y/repo/$(objfile "$app_c")"
refused_unpack "a commit object that does not hash to its id" 1 "do not hash to their names"
fresh_y
rm "$w/y/repo/$(objfile "$app_c")"
refused_unpack "an archive without a listed commit object" 1 "is not in the checked repository"
fresh_y
echo surprise > "$w/y/repo/summary"
refused_unpack "a repository that already has a summary" 1 "summary is made again"
fresh_y
printf '[remote "evil"]\nurl=file:///x\n' >> "$w/y/repo/config"
refused_unpack "a config with a remote" 2 "not the expected ones"
fresh_y
mkdir "$w/y/repo/deltas"
refused_unpack "static deltas" 1 "static deltas"
fresh_y
echo "<script></script>" > "$w/y/repo/evil.html"
refused_unpack "a stray file at the top of repo/" 1 "entries at its top"
fresh_y
mkdir -p "$w/y/repo/refs/heads/app/evil.app/x86_64"
printf '%s\n' "$app_c" > "$w/y/repo/refs/heads/app/evil.app/x86_64/stable"
refused_unpack "a ref that is not the app, an appstream ref or the legacy Locale (the path check comes before the list of heads)" 1 "not the files of an ostree repository"
fresh_y
app_parent=$(awk -F'\t' -v r="$app_ref" '$1 == r { print $3 }' "$w/commits/x86_64/refs.txt")
echo '# changed' >> "$w/y/repo/$(objfile "$app_parent")"
refused_unpack "an unlisted commit object that does not hash to its name" 1 "do not hash to their names"
fresh_y
touch "$w/y/repo/objects/$(printf '%s' "$app_c" | cut -c1-2)/${app_c#??}.commitmeta"
refused_unpack "a signature file of a listed commit" 1 "signature file already"
fresh_y
check "the honest archive has .commitmeta2 files, as flatpak build-update-repo writes them (xa.reachable)" tar_has "$w/checked.orig/checked-repo.tar" 'repo/objects/.*commitmeta2'
printf 'crafted\n' >> "$w/y/repo/objects/$(printf '%s' "$app_c" | cut -c1-2)/${app_c#??}.commitmeta2"
refused_unpack "a .commitmeta2 that was changed (flatpak parses it with the key at hand)" 1 "not the ones prepare-flatpak made"
fresh_y
mkdir -p "$w/y/repo/objects/00"
cp "$w/y/repo/objects/$(printf '%s' "$app_c" | cut -c1-2)/${app_c#??}.commitmeta2" "$w/y/repo/objects/00/$(printf 'a%.0s' $(seq 62)).commitmeta2"
refused_unpack "a .commitmeta2 that was added" 1 "not the ones prepare-flatpak made"
fresh_y
rm "$w/y/repo/objects/$(printf '%s' "$app_c" | cut -c1-2)/${app_c#??}.commitmeta2"
refused_unpack "a .commitmeta2 that was dropped" 1 "not the ones prepare-flatpak made"
cp "$w/checked.orig/checked-repo.tar" "$w/checked/checked-repo.tar"

# a symlink member under a matching pin
rm -rf "$w/y"
mkdir "$w/y"
tar -xf "$w/checked.orig/checked-repo.tar" -C "$w/y"
ln -s /etc/passwd "$w/y/repo/objects/link"
tar -C "$w/y" -cf "$w/checked/checked-repo.tar" repo
unpack_pinned "$(sha256_of "$w/checked/checked-repo.tar")" "$list_pin"
check "unpack refuses a symlink member under a matching pin" rc_is 2
check "(the message says plain files)" out_has "not a plain file"
check "(nothing was extracted)" not test -e "$w/signwork"
cp "$w/checked.orig/checked-repo.tar" "$w/checked/checked-repo.tar"
use_secret a
unpack_pinned "$orig_pin" "$list_pin"
drop_secret
check "unpack refuses to run with the secret in its environment" rc_is 2
check "(nothing was extracted)" not test -e "$w/signwork"
unpack_pinned "$orig_pin" "$list_pin"
check "and unpacks the real files again" rc_is 0
SIGNING_PUBKEY=/dev/null
job_check
SIGNING_PUBKEY=$keys/a/pub.asc
check "--check refuses a public key file it cannot read, before anyone is asked to approve" rc_is 2
check "(the message says so)" out_has "cannot read the fingerprint"
check "(nothing was written)" not test -e "$w/checked/checked-repo.tar"
end_case "check and sign share only the check's output: unpack runs no ostree, flatpak, gpg, git or network; a replaced archive or list, prepare's artifact, empty pins and a symlink are refused before tar"

# ---- 6s. unlisted refs: the summary the key signs lists them, so prepare pins them ----
make_world 39
add_published_ref
build_jobs
job_check
check "the check passes with an unlisted published ref" rc_is 0
check "(the extra ref is not on the sign list)" not file_has "$w/checked/sign-list.txt" "Locale"
check "prepare reports the hash of every head" test -n "$(out_of "$w/prepare.gho" heads_sha256)"
cp -a "$w/checked" "$w/checked.orig"
list_pin=$(out_of "$w/prepare.gho" signlist_sha256)
job_unpack
check "unpack accepts the honest archive" rc_is 0
fresh_y
printf '%s\n' "$extra_parent" > "$w/y/repo/refs/heads/$extra"
refused_unpack "an unlisted ref moved back to an older signed commit" 1 "not the ones prepare-flatpak made"
fresh_y
rm "$w/y/repo/refs/heads/$extra"
refused_unpack "an unlisted ref that was dropped" 1 "not the ones prepare-flatpak made"
fresh_y
echo '# changed' >> "$w/y/repo/$(objfile "$extra_head")"
refused_unpack "an unlisted head whose commit object was swapped (its xa.metadata would go into the summary)" 1 "do not hash to their names"
fresh_y
# the unlisted ref is dropped and its line is appended to the file of the ref before it, so that the text "ref TAB commit"
# of every head, rebuilt from the files, is the honest one
rm "$w/y/repo/refs/heads/$extra"
printf '%s\t%s\n' "$extra" "$extra_head" >> "$w/y/repo/refs/heads/$app_ref"
refused_unpack "an unlisted ref dropped and its line hidden in the file of the ref before it" 1 "cannot list the refs"
end_case "unlisted refs: a moved, dropped or added ref, a swapped head and a ref file that holds more than a commit id are refused by the unpack step, before the key"

# ---- 6d. gh-pages moved since the build: the check job refuses, long before the key is imported ----
make_world 23
build_jobs
git clone -q "file://$origin" "$w/other"
git -C "$w/other" checkout -q gh-pages
echo other > "$w/other/other.txt"
git -C "$w/other" add -A
git -C "$w/other" commit -q -m "Another release"
git -C "$w/other" push -q origin gh-pages
rt=$work/shim2
mkdir -p "$rt/bin"
for t in flatpak gpg ostree git; do
    real=$(command -v "$t")
    # shellcheck disable=SC2016 # the shim expands its own variables
    printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\nexec %s "$@"\n' "$t" "$rt" "$real" > "$rt/bin/$t"
    chmod +x "$rt/bin/$t"
done
: > "$rt/calls"
with_shims job_sign
check "the check exits 3 when gh-pages is not where the build left it" rc_is 3
check "(the message says stale base)" out_has "stale base"
check "the key was never imported" not file_has "$rt/calls" "--import"
check "the repository was not touched" not file_has "$rt/calls" "gpg-sign\\|build-update-repo"
check "gh-pages did ask: git ls-remote ran" file_has "$rt/calls" "^git ls-remote"
check "(no keyring is left)" no_leftovers
end_case "stale base: the check job refuses, so the sign job is never approved; the key was never imported, nothing was signed"

# ---- 7. an upload fails halfway, then the rerun completes ----
make_world 8
build_jobs
job_validate
FAKE_GH_NO_DIGEST=1
export FAKE_GH_NO_DIGEST
job_verify
job_sign
FAKE_GH_FAIL=upload:KuickShare-x86_64.flatpak
FAKE_GH_PARTIAL=1
export FAKE_GH_FAIL FAKE_GH_PARTIAL
job_publish
check "publish fails when an upload fails" rc_fails
check "the release is still a draft" state_is "draft 4 -"
check "gh-pages was not touched" same "$(pages_head)" "$base_sha"
FAKE_GH_FAIL=
FAKE_GH_PARTIAL=
export FAKE_GH_FAIL FAKE_GH_PARTIAL
job_publish
check "the rerun completes" rc_is 0
check "(it removed the unfinished upload)" out_has "removing the unfinished upload"
check "(it found the finished files by their content)" out_has "already on the release"
check "the release is complete" state_is "published 6 latest"
check "no file was uploaded twice" same "$(gh_count 'upload KuickShare-x86_64.AppImage')$(gh_count 'upload KuickShare-x86_64.AppImage.zsync')$(gh_count 'upload KuickShare-x86_64.flatpak')$(gh_count 'upload KuickShare-aarch64.flatpak')" 1111
end_case "upload fails partway: draft stays, rerun finishes without uploading again"

# ---- 7b. the list of releases lags behind the creation of the draft ----
make_world 41
build_jobs
job_verify
job_sign
FAKE_GH_LIST_LAG=2
export FAKE_GH_LIST_LAG
job_publish
check "publish waits for the new draft to be listed and completes" rc_is 0
check "(it said it was waiting)" out_has "not listed yet"
check "the release is complete" state_is "published 6 latest"
check "one draft was created" same "$(gh_count "create $RELEASE_TAG draft=True")" 1
make_world 42
build_jobs
job_verify
job_sign
FAKE_GH_LIST_LAG=9
export FAKE_GH_LIST_LAG
job_publish
check "publish fails when the draft stays unlisted" rc_fails
check "(the message says to run the job again)" out_has "run the job again"
check "gh-pages was not touched" same "$(pages_head)" "$base_sha"
FAKE_GH_LIST_LAG=
export FAKE_GH_LIST_LAG
job_publish
check "the rerun finds the draft and completes" rc_is 0
check "the release is complete after the rerun" state_is "published 6 latest"
check "still one draft created" same "$(gh_count "create $RELEASE_TAG draft=True")" 1
end_case "the list of releases lags behind a new draft: publish waits; past the wait it fails and the rerun finishes"

# ---- 8. an existing asset differs ----
make_world 9
build_jobs
job_verify
job_sign
mkdir -p "$w/bogus"
echo "not the AppImage" > "$w/bogus/KuickShare-x86_64.AppImage"
gh release create "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" --draft --verify-tag --target "$GITHUB_SHA" --title "$RELEASE_TAG" --notes-file "$w/assets/SHA256SUMS"
gh release upload "$RELEASE_TAG" "$w/bogus/KuickShare-x86_64.AppImage" --repo "$GITHUB_REPOSITORY"
job_publish
check "publish refuses to replace a different asset" rc_is 1
check "(the message says so)" out_has "refusing to overwrite"
check "nothing was deleted" not file_has "$FAKE_GH_LOG" "delete-asset"
check "the release is still a draft" state_is "draft 1 -"
check "gh-pages was not touched" same "$(pages_head)" "$base_sha"
end_case "an existing asset with other content: refused, never overwritten"

# ---- 9. released by hand ----
make_world 10
build_jobs
job_verify
job_sign
gh release create "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" --verify-tag --target "$GITHUB_SHA" --title "$RELEASE_TAG" --notes-file "$w/assets/SHA256SUMS"
job_publish
check "publish refuses a release that was published by hand without its files" rc_is 1
check "(the message says to release the next version)" out_has "release the next version"
check "nothing was uploaded to it" not file_has "$FAKE_GH_LOG" "upload"
check "gh-pages was not touched" same "$(pages_head)" "$base_sha"
end_case "release published by hand: refused, since a published release takes no new file"

# ---- 10. gh-pages pushed, release publication failed ----
make_world 11
build_jobs
job_verify
job_sign
FAKE_PAGES_STALE=1
export FAKE_PAGES_STALE
job_publish
check "publish fails when Pages does not serve the new repository" rc_fails
check "(the message says the release stays a draft)" out_has "stays a draft"
check "gh-pages has the new site" same "$(pages_file repo/summary)" "$(tar -xOf "$w/signed/site.tar" ./repo/summary)"
pushed=$(pages_head)
FAKE_PAGES_STALE=
FAKE_GH_FAIL=edit
export FAKE_PAGES_STALE FAKE_GH_FAIL
job_publish
check "publish fails when the release cannot be published" rc_fails
check "(the push was skipped on the rerun)" out_has "already has this site"
check "gh-pages is as the first run left it" same "$(pages_head)" "$pushed"
check "the release is still a draft" state_is "draft 6 -"
FAKE_GH_FAIL=
export FAKE_GH_FAIL
job_publish
check "the third run completes" rc_is 0
check "the release is published and the latest" state_is "published 6 latest"
check "gh-pages-previous still holds the old repository" same "$(git -C "$origin" rev-parse refs/heads/gh-pages-previous)" "$base_sha"
end_case "gh-pages pushed but release not published: reruns skip the push and finish"

# ---- 11. the base moved ----
make_world 12
build_jobs
job_verify
job_sign
git clone -q "file://$origin" "$w/other"
git -C "$w/other" checkout -q gh-pages
echo other > "$w/other/other.txt"
git -C "$w/other" add -A
git -C "$w/other" commit -q -m "Another release"
git -C "$w/other" push -q origin gh-pages
moved=$(pages_head)
job_publish
check "publish exits 3 when gh-pages is not the base" rc_is 3
check "(the message says another release got there first)" out_has "another release got there first"
check "gh-pages is untouched" same "$(pages_head)" "$moved"
check "there is no gh-pages-previous" not git -C "$origin" rev-parse --verify -q refs/heads/gh-pages-previous
check "the release is still a draft" state_is "draft 6 -"
end_case "base moved: exit 3, origin untouched, release stays a draft"

# ---- 12. rollback from gh-pages-previous ----
full_release 13
check "the release went through" rc_is 0
git -C "$w/checkout" fetch -q origin gh-pages-previous
git -C "$w/checkout" push -q --force origin FETCH_HEAD:refs/heads/gh-pages
check "gh-pages is the old repository again" same "$(pages_head)" "$base_sha"
check "the old summary is served again" same "$(pages_file repo/summary)" "$(git -C "$site" show HEAD:repo/summary)"
check "an immutable release cannot be put back to draft" not gh release edit "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" --draft=true
gh release edit "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" --prerelease
check "it is marked a pre-release instead, with its assets" state_is "prerelease 6 latest"
end_case "rollback: gh-pages-previous restores the old repository; the release becomes a pre-release, not a draft"

# ---- 13b. a rerun after the publication: nothing is uploaded again ----
full_release 46
check "the release went through" rc_is 0
pushed=$(pages_head)
job_publish
check "a rerun of publish on the published release succeeds" rc_is 0
check "(every file was already there)" out_has "already on the published release"
check "nothing was uploaded twice" same "$(gh_count 'upload KuickShare-x86_64.AppImage')" 1
check "gh-pages did not move" same "$(pages_head)" "$pushed"
check "the release is still published and the latest" state_is "published 6 latest"
end_case "rerun after the publication: every file is already on the immutable release, so publish only checks it"

# ---- 13c. a published release with a file of other content ----
make_world 47
build_jobs
job_verify
job_sign
mkdir -p "$w/bogus"
echo "not the AppImage" > "$w/bogus/KuickShare-x86_64.AppImage"
gh release create "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" --draft --verify-tag --target "$GITHUB_SHA" --title "$RELEASE_TAG" --notes-file "$w/assets/SHA256SUMS"
gh release upload "$RELEASE_TAG" "$w/bogus/KuickShare-x86_64.AppImage" --repo "$GITHUB_REPOSITORY"
gh release edit "$RELEASE_TAG" --repo "$GITHUB_REPOSITORY" --draft=false
job_publish
check "publish refuses a published release with a file of other content" rc_is 1
check "(the message says the content differs and to release the next version)" out_has "with other content: a published release cannot change"
check "nothing else was uploaded" same "$(grep -c '^upload ' "$FAKE_GH_LOG")" 1
check "gh-pages was not touched" same "$(pages_head)" "$base_sha"
end_case "a published release with a file of other content: refused, it cannot be fixed"

# ---- 13. no release below an existing one ----
make_world 14
tag_seed() { git -C "$seed" tag -a "$1" -m "$1" "v1.2.3^{commit}"; git -C "$seed" push -q "$origin" "$1"; git -C "$w/checkout" fetch -q --tags origin; }
tag_seed v1.2.2
tag_seed v1.2.4-rc.1
tag_seed v9.9.9-rc.1
tag_seed not-a-release
job_validate
check "an older tag, prerelease-looking tags and other tags do not block the newest release" rc_is 0
tag_seed v1.2.10
job_validate
check "a release below an existing tag (v1.2.10 is above v1.2.3 in version order) is refused" rc_is 1
check "(the message names the newest tag)" out_has "the newest release tag is v1.2.10, not v1.2.3"
tag_seed v1.3.0
job_validate
check "still refused with a newer tag" rc_is 1
check "(the message names the newest tag)" out_has "the newest release tag is v1.3.0"
end_case "anti-downgrade: only the newest vMAJOR.MINOR.PATCH tag is released; other tags do not count"

# ---- 14. a refused push moves nothing, and is not "another writer" ----
make_world 15
build_jobs
job_verify
job_sign
# A server that refuses gh-pages (a ruleset, an outage) but would take gh-pages-previous.
# shellcheck disable=SC2016 # the hook expands $1 itself
printf '#!/bin/sh\n[ "$1" != refs/heads/gh-pages ] || { echo "refused by the test" >&2; exit 1; }\n' > "$origin/hooks/update"
chmod +x "$origin/hooks/update"
job_publish
check "publish exits 1 when the push fails and neither branch moved" rc_is 1
check "(the message says nothing moved)" out_has "neither branch has moved"
check "(and does not blame another writer)" not out_has "another writer"
check "gh-pages is untouched" same "$(pages_head)" "$base_sha"
check "gh-pages-previous was not written either" not git -C "$origin" rev-parse --verify -q refs/heads/gh-pages-previous
check "the release is still a draft" state_is "draft 6 -"
rm "$origin/hooks/update"
job_publish
check "the rerun completes" rc_is 0
check "gh-pages-previous holds the old repository" same "$(git -C "$origin" rev-parse refs/heads/gh-pages-previous)" "$base_sha"
check "the release is published and the latest" state_is "published 6 latest"
end_case "push refused by the server: exit 1, neither branch moved, the rerun completes"

# ---- 15. a writer gets in during the push ----
make_world 16
build_jobs
job_verify
job_sign
# A server that moves gh-pages by itself, as another release would (the variables are unset because a hook may not update
# refs inside the quarantine of a push), and then refuses the push.
# shellcheck disable=SC2016 # the hook expands its own variables
printf '#!/bin/sh\nunset GIT_QUARANTINE_PATH GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES\nt=$(git rev-parse "refs/heads/gh-pages^{tree}")\nc=$(git commit-tree "$t" -p refs/heads/gh-pages -m "Another release")\ngit update-ref refs/heads/gh-pages "$c"\necho "refused by the test" >&2\nexit 1\n' > "$origin/hooks/pre-receive"
chmod +x "$origin/hooks/pre-receive"
job_publish
rm "$origin/hooks/pre-receive"
check "publish exits 3 when gh-pages moved during the push" rc_is 3
check "(the message says another writer changed it)" out_has "another writer"
check "gh-pages is the other writer's commit, not ours" not same "$(pages_head)" "$base_sha"
check "gh-pages-previous was not written" not git -C "$origin" rev-parse --verify -q refs/heads/gh-pages-previous
check "the release is still a draft" state_is "draft 6 -"
end_case "a writer moves gh-pages during the push: exit 3, nothing of ours pushed"

# ---- 15b. the push lands, the acknowledgement is lost ----
make_world 19
build_jobs
job_verify
job_sign
# A server that takes the push and then dies before it can say so: once the refs are committed (reference-transaction hook,
# state "committed"), the hook kills its parent, git receive-pack. The client reports "the remote end hung up unexpectedly"
# while gh-pages and gh-pages-previous have both moved.
# shellcheck disable=SC2016 # the hook expands its own variables
printf '#!/bin/sh\n[ "$1" = committed ] || exit 0\ngrep -q " refs/heads/gh-pages$" || exit 0\nkill -9 $PPID\n' > "$origin/hooks/reference-transaction"
chmod +x "$origin/hooks/reference-transaction"
job_publish
rm "$origin/hooks/reference-transaction"
check "publish exits 0 although git reported a failure" rc_is 0
check "(the client did see the failure)" out_has "hung up unexpectedly"
check "(the message says the push had landed)" out_has "the push had landed"
check "gh-pages is the new site" same "$(pages_file repo/summary)" "$(tar -xOf "$w/signed/site.tar" ./repo/summary)"
check "gh-pages-previous holds the old repository" same "$(git -C "$origin" rev-parse refs/heads/gh-pages-previous)" "$base_sha"
check "the release is published and the latest" state_is "published 6 latest"
end_case "the push lands but its acknowledgement is lost: the run goes on and publishes"

# ---- 16. gh-pages-previous refused, gh-pages alone would pass ----
make_world 17
build_jobs
job_verify
job_sign
# shellcheck disable=SC2016 # the hook expands $1 itself
printf '#!/bin/sh\n[ "$1" != refs/heads/gh-pages-previous ] || { echo "refused by the test" >&2; exit 1; }\n' > "$origin/hooks/update"
chmod +x "$origin/hooks/update"
job_publish
check "publish fails when gh-pages-previous is refused" rc_is 1
check "gh-pages is untouched (the push is atomic)" same "$(pages_head)" "$base_sha"
check "gh-pages-previous does not exist" not git -C "$origin" rev-parse --verify -q refs/heads/gh-pages-previous
check "the release is still a draft" state_is "draft 6 -"
end_case "gh-pages-previous refused: gh-pages does not move either"

# ---- 17. the first release: there is no gh-pages yet ----
make_world 18
git -C "$origin" update-ref -d refs/heads/gh-pages
base_sha=-
# What the build job does without a gh-pages: an empty directory instead of the clone.
rm -rf "$w/commits" "$w/dist"
for a in $arches; do build_leg_empty "$a" stable "first 1.2.3"; done
check "the export records no base" file_has "$w/commits/x86_64/refs.txt" "^base	-$"
make_assets "$w/dist" 1.2.3
job_prepare
job_verify
job_sign
check "sign accepts the first release" rc_is 0
check "(and reports no base)" file_has "$w/sign.out" "built on gh-pages -"
job_publish
check "publish exits 0 with SITE_BASE_SHA=-" rc_is 0
check "gh-pages exists now" test -n "$(pages_head)"
check "there is no gh-pages-previous" not git -C "$origin" rev-parse --verify -q refs/heads/gh-pages-previous
check "gh-pages is the new site" same "$(pages_file repo/summary)" "$(tar -xOf "$w/signed/site.tar" ./repo/summary)"
check "the release is published and the latest" state_is "published 6 latest"
end_case "first release: no gh-pages, SITE_BASE_SHA=-: pushed without gh-pages-previous"

# ---- 17b. finish builds the bundle; a failing build-bundle stops it before any output ----
make_world 69
build_jobs
FAKE_FLATPAK_FAIL=build-bundle
job_sign
check "finish refuses to go on when build-bundle fails" rc_is 1
check "(it says so)" file_has "$w/sign.out" "flatpak build-bundle failed"
check "it wrote no site and no bundle" test ! -e "$w/signed/site.tar" -a ! -e "$w/signed/KuickShare-x86_64.flatpak"
FAKE_FLATPAK_FAIL=
end_case "build-bundle fails: finish stops before any output"

# ---- 17b2. build-bundle changes the repository ----
make_world 79
build_jobs
FAKE_FLATPAK_TAMPER=build-bundle
job_sign
check "finish refuses a build-bundle that changed a file of the repository" rc_is 1
check "(it says so)" file_has "$w/sign.out" "flatpak build-bundle changed the repository"
check "it wrote no site and no bundle" test ! -e "$w/signed/site.tar" -a ! -e "$w/signed/KuickShare-x86_64.flatpak"
FAKE_FLATPAK_TAMPER=
end_case "build-bundle changes the repository: finish refuses it before any output"

# ---- 17c. check-bundle: the commit the bundle installs, its signature, its hash ----
make_world 70
build_jobs
job_sign
check "a good bundle passes check-bundle" rc_is 0
mkdir "$w/bx"
tar -xf "$w/signed/site.tar" -C "$w/bx"
app_ref=app/$app_id/x86_64/stable
app_commit=$(ostree --repo="$w/bx/repo" rev-parse "$app_ref")
# the refs.txt of another build: it lists another commit for the app ref
other=$(echo other | sha256sum | cut -d' ' -f1)
awk -F'\t' -v OFS='\t' -v r="$app_ref" -v c="$other" '$1 == r { $2 = c } 1' "$w/commits/x86_64/refs.txt" > "$w/bx/refs-other.txt"
job_check_bundle "$w/signed/KuickShare-x86_64.flatpak" "$w/bx/refs-other.txt"
check "check-bundle refuses a bundle whose commit is not the listed app commit" rc_is 1
check "(it names the commit)" out_has "not the listed app commit $other"
# a bundle with no signature and no key (flatpak installs it; only the pinned-key pull catches it)
cp -a "$w/bx/repo" "$w/bx/unsigned"
rm "$w/bx/unsigned/objects/$(printf '%s' "$app_commit" | cut -c1-2)/${app_commit#??}.commitmeta"
flatpak build-bundle --arch=x86_64 "$w/bx/unsigned" "$w/bx/unsigned.flatpak" "$app_id" stable
job_check_bundle "$w/bx/unsigned.flatpak"
check "check-bundle refuses a commit without a signature" rc_is 1
check "(it says the pinned key did not sign it)" out_has "not signed by the pinned key"
# a bundle signed by another key, which it carries itself
cp -a "$w/bx/unsigned" "$w/bx/other-key"
flatpak build-sign --gpg-sign="$(cat "$keys/b/fpr")" --gpg-homedir="$keys/b" "$w/bx/other-key" "$app_id" stable
flatpak build-bundle --arch=x86_64 --gpg-keys="$keys/b/pub.asc" "$w/bx/other-key" "$w/bx/other-key.flatpak" "$app_id" stable
job_check_bundle "$w/bx/other-key.flatpak"
check "check-bundle refuses a commit signed by another key, though the bundle installs" rc_is 1
check "(the pinned key did not sign it)" out_has "not signed by the pinned key"
# a bundle that is not the one finish reported
run env EXPECT_SHA256_FLATPAK="$(sha256_of "$w/signed/KuickShare-x86_64.flatpak")" EXPECT_REFS_SHA256="$(sha256_of "$w/commits/x86_64/refs.txt")" \
    "$rel/check-flatpak-bundle.sh" "$w/bx/other-key.flatpak" "$w/commits/x86_64/refs.txt"
check "check-bundle refuses a bundle with another hash" rc_is 1
check "(before it installs anything)" out_has "the bundle is not the one the earlier job produced"
use_secret a
run "$rel/check-flatpak-bundle.sh" "$w/signed/KuickShare-x86_64.flatpak" "$w/commits/x86_64/refs.txt"
drop_secret
check "check-bundle refuses to run with the signing key" rc_is 2
end_case "check-bundle: wrong commit, no signature, another key, wrong hash, the secret"

# ---- 17e. the arch of a release: one folder and one pin per release arch and nothing else ----
make_world 87
build_jobs
job_verify
job_sign
check "the honest run passes" rc_is 0
rcs_with_dir() { # <refs folder> [<pin of the x86_64 refs.txt> [<pin of the aarch64 refs.txt>]]: the exit status of --check, --unpack and finish with that folder
    rd_dir=$1
    rd_pin=${2-$(sha256_of "$w/commits/x86_64/refs.txt")}
    rd_apin=${3-$(sha256_of "$w/commits/aarch64/refs.txt")}
    rm -rf "$w/checked-x" "$w/signwork-x" "$w/signed-x"
    run env EXPECT_REFS_SHA256_X86_64="$rd_pin" EXPECT_REFS_SHA256_AARCH64="$rd_apin" "$rel/sign-flatpak-repo.sh" --check "$w/prepared/prepared.tar" "$w/prepared/sign-list.txt" "$rd_dir" "$w/checked-x"
    rd_a=$rc
    sign_side EXPECT_CHECKED_SHA256="$(out_of "$w/check.gho" checked_sha256)" EXPECT_SIGNLIST_SHA256="$(out_of "$w/prepare.gho" signlist_sha256)" \
        EXPECT_REFS_SHA256_X86_64="$rd_pin" EXPECT_REFS_SHA256_AARCH64="$rd_apin" EXPECT_HEADS_SHA256="$(out_of "$w/prepare.gho" heads_sha256)" \
        "$rel/sign-flatpak-repo.sh" --unpack "$w/checked/checked-repo.tar" "$w/checked/sign-list.txt" "$rd_dir" "$w/signwork-x"
    rd_b=$rc
    run env EXPECT_REFS_SHA256_X86_64="$rd_pin" EXPECT_REFS_SHA256_AARCH64="$rd_apin" "$rel/finish-flatpak-repo.sh" "$w/prepared/prepared.tar" "$w/prepared/sign-list.txt" "$w/signed-repo/signed-repo.tar" "$rd_dir" "$w/signed-x"
    rd_c=$rc
    echo "$rd_a $rd_b $rd_c"
}
check "the folder of the build passes --check, --unpack and finish" same "$(rcs_with_dir "$w/commits")" "0 0 0"
mkdir "$w/arch-empty"
check "a missing arch folder: --check, --unpack and finish exit 2" same "$(rcs_with_dir "$w/arch-empty")" "2 2 2"
check "(the message names the release arches)" out_has "not exactly the release arches 'aarch64 x86_64'"
check "a missing pin: --check, --unpack and finish exit 2" same "$(rcs_with_dir "$w/commits" "")" "2 2 2"
check "(the message names the variable)" out_has "EXPECT_REFS_SHA256_X86_64 must be the hash"
cp -a "$w/commits" "$w/arch-extra"
mkdir "$w/arch-extra/riscv64"
check "an extra arch folder (riscv64): --check, --unpack and finish exit 2" same "$(rcs_with_dir "$w/arch-extra")" "2 2 2"
# a refs.txt that names the ref of another arch, with the pin of the file as it is
cp -a "$w/commits" "$w/arch-wrong"
sed -i 's|/x86_64/|/aarch64/|' "$w/arch-wrong/x86_64/refs.txt"
check "a refs.txt that lists another arch's ref: --check, --unpack and finish exit 2" same "$(rcs_with_dir "$w/arch-wrong" "$(sha256_of "$w/arch-wrong/x86_64/refs.txt")")" "2 2 2"
check "(the message names the ref it wants)" out_has "is not app/$app_id/x86_64/stable, the only ref a release exports for x86_64"
# prepare: the same refusals
run "$rel/prepare-flatpak-repo.sh" "$w/arch-empty" "$w/prepared-x"
check "prepare refuses a folder without the arch" rc_is 2
run "$rel/prepare-flatpak-repo.sh" "$w/arch-extra" "$w/prepared-x"
check "prepare refuses a folder with an extra arch" rc_is 2
run env -u EXPECT_COMMITS_SHA256_X86_64 "$rel/prepare-flatpak-repo.sh" "$w/commits" "$w/prepared-x"
check "prepare refuses a missing pin of the commits archive" rc_is 2
check "nothing was prepared by the refusals" not test -e "$w/prepared-x/prepared.tar"
end_case "arch inputs: a missing or extra arch folder and a missing pin exit 2 in prepare, check, unpack and finish; another arch's ref exits 2 in check, unpack and finish"

# ---- 17f. the arch of a job: no default, and a bundle is installed on a host of its own arch only ----
run env -u KUICKSHARE_FLATPAK_ARCH "$rel/export-flatpak-commits.sh" "$w/pages-x86_64" "$w/commits-na"
check "export refuses an unset arch" rc_is 2
check "(the message names the variable)" out_has "KUICKSHARE_FLATPAK_ARCH is not set"
run env KUICKSHARE_FLATPAK_ARCH= "$rel/export-flatpak-commits.sh" "$w/pages-x86_64" "$w/commits-na"
check "export refuses an empty arch" rc_is 2
run env KUICKSHARE_FLATPAK_ARCH=riscv64 "$rel/export-flatpak-commits.sh" "$w/pages-x86_64" "$w/commits-na"
check "export refuses an unknown arch" rc_is 2
check "(the message lists the release arches)" out_has "not one of: x86_64 aarch64"
check "export wrote nothing" not test -e "$w/commits-na"
cb_hash=$(sha256_of "$w/signed/KuickShare-x86_64.flatpak")
cb_pin=$(sha256_of "$w/commits/x86_64/refs.txt")
run env -u KUICKSHARE_FLATPAK_ARCH EXPECT_SHA256_FLATPAK="$cb_hash" EXPECT_REFS_SHA256="$cb_pin" "$rel/check-flatpak-bundle.sh" "$w/signed/KuickShare-x86_64.flatpak" "$w/commits/x86_64/refs.txt"
check "check-bundle refuses an unset arch" rc_is 2
run env KUICKSHARE_FLATPAK_ARCH= EXPECT_SHA256_FLATPAK="$cb_hash" EXPECT_REFS_SHA256="$cb_pin" "$rel/check-flatpak-bundle.sh" "$w/signed/KuickShare-x86_64.flatpak" "$w/commits/x86_64/refs.txt"
check "check-bundle refuses an empty arch" rc_is 2
run env KUICKSHARE_FLATPAK_ARCH=riscv64 EXPECT_SHA256_FLATPAK="$cb_hash" EXPECT_REFS_SHA256="$cb_pin" "$rel/check-flatpak-bundle.sh" "$w/signed/KuickShare-x86_64.flatpak" "$w/commits/x86_64/refs.txt"
check "check-bundle refuses an unknown arch" rc_is 2
cb_host=aarch64
job_check_bundle
cb_host=
check "check-bundle refuses a host whose default arch is another one" rc_is 2
check "(the message says so)" out_has "default arch is aarch64, not x86_64"
FAKE_FLATPAK_DEFAULT_ARCH=aarch64
export FAKE_FLATPAK_DEFAULT_ARCH
run env -u KUICKSHARE_FLATPAK_ARCH "$rel/post-publish.sh"
check "post-publish refuses an unset arch" rc_is 2
run env KUICKSHARE_FLATPAK_ARCH=riscv64 "$rel/post-publish.sh"
check "post-publish refuses an unknown arch" rc_is 2
run "$rel/post-publish.sh"
check "post-publish refuses a host whose default arch is another one" rc_is 2
check "(the message says so)" out_has "default arch is aarch64, not x86_64"
FAKE_FLATPAK_DEFAULT_ARCH=
export FAKE_FLATPAK_DEFAULT_ARCH
job_check_bundle
check "and passes on a host of its arch" rc_is 0
rm -f "$w/assets/SHA256SUMS"
run env -u EXPECT_SHA256_FLATPAK_X86_64 "$rel/verify-assets.sh" "$w/assets"
check "verify refuses a missing pin of the bundle of an arch" rc_is 2
check "(the message names the variable)" out_has "EXPECT_SHA256_FLATPAK_X86_64 is not set"
job_verify
check "verify passes with the pins" rc_is 0
check "SHA256SUMS lists the AppImage, the zsync, the tarball, then the bundle of each arch" same "$(awk '{ print $2 }' "$w/assets/SHA256SUMS" | paste -sd' ')" "KuickShare-x86_64.AppImage KuickShare-x86_64.AppImage.zsync KuickShare-x86_64.tar.gz KuickShare-x86_64.flatpak KuickShare-aarch64.flatpak"
end_case "arch of a job: export, check-bundle and post-publish have no default and refuse an unknown arch, check-bundle and post-publish a host of another arch, verify a missing pin; SHA256SUMS order"

# ---- 17d. attestations: a file without one, an attestation of another commit ----
make_world 71
build_jobs
job_verify
job_sign
ATTEST_BY_HAND=1
FAKE_GH_ATTEST_COMMIT=$GITHUB_SHA
FAKE_GH_ATTEST_REF=refs/tags/$RELEASE_TAG
FAKE_GH_ATTESTED=$(for f in "$w/assets"/*; do [ "$(basename "$f")" = KuickShare-x86_64.tar.gz ] || printf '%s,' "$(sha256_of "$f")"; done)
export FAKE_GH_ATTEST_COMMIT FAKE_GH_ATTEST_REF FAKE_GH_ATTESTED
job_publish
check "publish refuses a file without an attestation" rc_is 1
check "(it names the file)" out_has "KuickShare-x86_64.tar.gz has no valid attestation"
check "no release was created" state_is none
check "gh-pages was not touched" same "$(pages_head)" "$base_sha"
check "nothing was written on GitHub" not file_has "$FAKE_GH_LOG" "^\\(create\\|upload\\|edit\\)"
end_case "attest-missing: one file without an attestation, publish exits 1 before anything is written"

make_world 72
build_jobs
job_verify
job_sign
ATTEST_BY_HAND=1
ASSETS_DIR=$w/assets
attest_assets
FAKE_GH_ATTEST_COMMIT=$(echo other | sha1sum | cut -d' ' -f1)
export FAKE_GH_ATTEST_COMMIT
job_publish
check "publish refuses an attestation of another commit" rc_is 1
check "(it says the attestation is not valid for this commit)" out_has "has no valid attestation of the release workflow for $GITHUB_SHA"
check "no release was created" state_is none
check "gh-pages was not touched" same "$(pages_head)" "$base_sha"
end_case "attest-other-commit: the attestation is for another commit, publish exits 1 before anything is written"

# ---- 17e. the tag moves after the checks ----
make_world 73
build_jobs
job_verify
job_sign
FAKE_GH_ON_UPLOAD=tag
export FAKE_GH_ON_UPLOAD
job_publish
check "publish stops when the tag moved during the uploads" rc_is 1
check "(it names the tag)" out_has "the tag v1.2.3 on the remote points to"
check "gh-pages was not pushed" same "$(pages_head)" "$base_sha"
check "the release is still a draft" state_is "draft 6 -"
end_case "the tag moves during the uploads: exit 1, gh-pages not pushed"

make_world 74
build_jobs
job_verify
job_sign
FAKE_PAGES_ON_POLL=tag
export FAKE_PAGES_ON_POLL
job_publish
check "publish stops when the tag moved while it waited for Pages" rc_is 1
check "(it names the tag)" out_has "the tag v1.2.3 on the remote points to"
check "the release stays a draft" state_is "draft 6 -"
end_case "the tag moves during the Pages wait: exit 1, the release stays a draft"

make_world 75
build_jobs
job_verify
job_sign
FAKE_PAGES_ON_POLL=asset
export FAKE_PAGES_ON_POLL
job_publish
check "publish stops when an asset changed while it waited for Pages" rc_is 1
check "(it names the asset)" out_has "on the release is not the verified file"
check "the release stays a draft" state_is "draft 6 -"
end_case "an asset changes during the Pages wait: exit 1, the release stays a draft"

# ---- 17f. post-publish ----
full_release 76
check "the release is published" state_is "published 6 latest"
job_post_publish
check "post-publish passes after a good release" rc_is 0
check "(it installed the app from Pages at the version of the tag)" out_has "installs from https://pages.example/KuickShare at version 1.2.3"
check "(it verified the release)" file_has "$FAKE_GH_LOG" "^release verify v1.2.3$"
FAKE_GH_FAIL=release-verify
export FAKE_GH_FAIL
job_post_publish
check "post-publish fails when the release has no attestation" rc_is 1
FAKE_GH_FAIL=
export FAKE_GH_FAIL
saved_key=$SIGNING_PUBKEY
: > "$FAKE_FLATPAK_LOG"
SIGNING_PUBKEY=$keys/b/pub.asc
export SIGNING_PUBKEY
job_post_publish
check "post-publish fails when the GPGKey of the .flatpakrepo is not the pinned key" rc_is 1
check "(it says so, before the repository is added)" out_has "byte for byte"
check "(flatpak was not asked to add the remote)" not file_has "$w/flatpak.log" "^remote-add"
SIGNING_PUBKEY=$saved_key
export SIGNING_PUBKEY
FAKE_FLATPAK_VERSION=9.9.9
export FAKE_FLATPAK_VERSION
job_post_publish
check "post-publish fails when the installed version is not the tag's" rc_is 1
check "(it names both)" out_has "is version '9.9.9', not 1.2.3"
FAKE_FLATPAK_VERSION=
export FAKE_FLATPAK_VERSION
saved_url=$DOWNLOAD_BASE_URL
DOWNLOAD_BASE_URL=$saved_url/missing
export DOWNLOAD_BASE_URL
job_post_publish
check "post-publish fails on a download that does not exist" rc_is 1
check "(it names the URL)" out_has "cannot download $saved_url/missing/"
DOWNLOAD_BASE_URL=$saved_url
export DOWNLOAD_BASE_URL
: > "$FAKE_FLATPAK_LOG"
job_post_publish
check "post-publish passes again with all of it restored" rc_is 0
check "(and it was never given the token after gh: flatpak ran without it)" not file_has "$w/flatpak.log" "SAW GH_TOKEN"
blob=$(find "$FAKE_GH_STATE.blobs" -type f | sort | head -n 1)
echo tampered >> "$blob"
job_post_publish
check "post-publish fails on a download that is not the published file" rc_is 1
check "(it says the downloaded files are not the release files)" out_has "downloaded files are not the release files"
end_case "post-publish: a good release passes; no release attestation or a changed download fails"

# ---- release candidates: tag vX.Y.Z-rc.N, Flatpak branch beta ----
candidate_world() { # <number> [<X.Y.Z>, default 1.3.0] [<N>, default 1] [notag]: a world whose main has a commit at the candidate (tagged and pushed unless "notag"), the branch beta and the download base of the tag
    make_world "$1"
    rc_core=${2-1.3.0}
    rc_n=${3-1}
    sed -i "s/^version = \"1.2.3\"/version = \"$rc_core\"/" "$seed/Cargo.toml"
    sed -i "s/VERSION 1.2.3/VERSION $rc_core/" "$seed/src/shell/CMakeLists.txt"
    sed -i "s|<release version=\"1.2.3\" date=\"2026-01-01\">|<release version=\"$rc_core-rc.$rc_n\" date=\"2026-01-01\" type=\"development\">|" "$seed/data/$app_id.metainfo.xml"
    printf '[[package]]\nname = "kuickshare-core"\nversion = "%s"\n' "$rc_core" > "$seed/Cargo.lock"
    git -C "$seed" add -A
    git -C "$seed" commit -q -m "Release candidate $rc_core-rc.$rc_n"
    git -C "$seed" push -q "$origin" main
    if [ "${4-}" != notag ]; then
        git -C "$seed" tag -a "v$rc_core-rc.$rc_n" -m "v$rc_core-rc.$rc_n"
        git -C "$seed" push -q "$origin" "v$rc_core-rc.$rc_n"
    fi
    git -C "$w/checkout" pull -q --ff-only origin main
    git -C "$w/checkout" fetch -q --tags origin
    rel_version=$rc_core-rc.$rc_n
    RELEASE_TAG=v$rel_version
    GITHUB_SHA=$(git -C "$w/checkout" rev-parse HEAD)
    pre_sha=$GITHUB_SHA
    KUICKSHARE_FLATPAK_BRANCH=beta
    DOWNLOAD_BASE_URL=https://github.example/$GITHUB_REPOSITORY/releases/download/$RELEASE_TAG
    FAKE_DOWNLOAD_URL=$DOWNLOAD_BASE_URL
    FAKE_DOWNLOAD_TAG=$RELEASE_TAG
    export RELEASE_TAG GITHUB_SHA KUICKSHARE_FLATPAK_BRANCH DOWNLOAD_BASE_URL FAKE_DOWNLOAD_URL FAKE_DOWNLOAD_TAG
}
drop_tag() { # <tag>: gone from the seed, origin and the checkout
    git -C "$seed" tag -d "$1" > /dev/null
    git -C "$seed" push -q "$origin" ":refs/tags/$1"
    git -C "$w/checkout" tag -d "$1" > /dev/null 2>&1 || true
}
with_branch() { # <value or "unset"> <job>: the same job with another KUICKSHARE_FLATPAK_BRANCH (the caller's own is restored)
    b_saved=${KUICKSHARE_FLATPAK_BRANCH-unset}
    if [ "$1" = unset ]; then unset KUICKSHARE_FLATPAK_BRANCH; else KUICKSHARE_FLATPAK_BRANCH=$1; export KUICKSHARE_FLATPAK_BRANCH; fi
    "$2"
    if [ "$b_saved" = unset ]; then unset KUICKSHARE_FLATPAK_BRANCH; else KUICKSHARE_FLATPAK_BRANCH=$b_saved; export KUICKSHARE_FLATPAK_BRANCH; fi
}
build_jobs_beta() { # the build jobs of a candidate: an empty folder instead of a clone of gh-pages, the app refs beta
    rm -rf "$w/commits" "$w/dist"
    for a in $arches; do build_leg_empty "$a" beta "built $rc_core-rc.$rc_n"; done
    make_assets "$w/dist" "$rc_core"
    job_prepare
}
job_publish_rc() { # [NAME=value...]: the publish job of a candidate, which has no site inputs
    ASSETS_DIR=$w/assets
    EXPECT_SUMS_SHA256=$(sha256_of "$w/assets/SHA256SUMS")
    export ASSETS_DIR EXPECT_SUMS_SHA256
    [ -n "$ATTEST_BY_HAND" ] || attest_assets
    run env -u SITE_TAR -u EXPECT_SITE_SHA256 -u SITE_BASE_SHA "$@" "$rel/publish.sh"
}

candidate_world 5c
run env GITHUB_OUTPUT="$w/cand.gho" "$rel/check-version.sh"
check "a candidate tag on candidate sources passes" rc_is 0
check "it writes the core as the version, the tag and the branch beta" same "$(cat "$w/cand.gho")" "version=1.3.0
tag=v1.3.0-rc.1
branch=beta"
rm -f "$w/cand.gho"
run env -u RELEASE_TAG GITHUB_OUTPUT="$w/cand.gho" "$rel/check-version.sh" --current
check "a manual run on candidate sources passes" rc_is 0
check "it names the candidate, with the core as the version" same "$(cat "$w/cand.gho")" "version=1.3.0
tag=v1.3.0-rc.1
branch=beta"
with_tag v1.4.0-rc.1 job_validate
check "a candidate of another version than the sources fails" rc_is 1
check "(the message names Cargo.toml)" out_has "Cargo.toml says '1.3.0', the tag says '1.4.0'"
with_tag v1.3.0 job_validate
check "the release tag on candidate sources fails" rc_is 1
check "(the message names the metainfo entry)" out_has "the first <release> of the metainfo is '1.3.0-rc.1', the tag says '1.3.0'"
meta_xml=$w/checkout/data/$app_id.metainfo.xml
sed -i 's|<release version="1.3.0-rc.1" date="2026-01-01" type="development">|<release version="1.3.0" date="2026-01-01">|' "$meta_xml"
job_validate
check "a candidate tag on a release entry fails" rc_is 1
check "(the message names the entry)" out_has "the first <release> of the metainfo is '1.3.0', the tag says '1.3.0-rc.1'"
git -C "$w/checkout" checkout -q -- "data/$app_id.metainfo.xml"
sed -i 's| type="development"||' "$meta_xml"
job_validate
check "a candidate entry without type=development fails" rc_is 1
check "(the message says so)" out_has "is a candidate without type=\"development\""
git -C "$w/checkout" checkout -q -- "data/$app_id.metainfo.xml"
tag_seed v1.3.0
job_validate
check "a candidate tag below a release tag of its version fails" rc_is 1
check "(the message names the release tag)" out_has "the newest release tag is v1.3.0, not below v1.3.0-rc.1"
drop_tag v1.3.0
tag_seed v1.3.0-rc.2
job_validate
check "rc.1 after rc.2 fails" rc_is 1
check "(the message names rc.2)" out_has "the newest candidate of 1.3.0 is v1.3.0-rc.2, not below v1.3.0-rc.1"
drop_tag v1.3.0-rc.2
job_validate
check "it passes again once the other tags are gone" rc_is 0
make_world 5d
sed -i 's|<release version="1.2.2" date="2025-12-01">|<release version="1.2.2-rc.1" date="2025-12-01" type="development">|' "$w/checkout/data/$app_id.metainfo.xml"
job_validate
check "a development entry left under a release tag fails" rc_is 1
check "(the message says that a release replaces its candidates)" out_has "a release replaces its candidates"
end_case "candidate tag: outputs and --current; refuses a release tag or a stable entry on candidate sources, a missing type, a candidate below a release tag or below a later candidate, a development entry left under a release"

candidate_world 5x 1.3.0 1 notag
job_pretag
check "pre-tag: a candidate commit on main with a free tag passes" rc_is 0
check "(the message says the tag is free)" out_has "v1.3.0-rc.1 is free"
git -C "$seed" tag -a v1.4.0-rc.1 -m x
git -C "$seed" tag -a v1.2.9 -m x
git -C "$seed" push -q "$origin" v1.4.0-rc.1 v1.2.9
job_pretag
check "a candidate of another version and a release below the version do not count" rc_is 0
git -C "$seed" tag -a v1.3.0 -m x
git -C "$seed" push -q "$origin" v1.3.0
job_pretag
check "a release tag of the version on origin, not fetched, fails" rc_is 1
check "(the message names it)" out_has "the newest release tag is v1.3.0, not below v1.3.0-rc.1"
git -C "$seed" push -q "$origin" :refs/tags/v1.3.0
git -C "$seed" tag -a v1.3.0-rc.2 -m x
git -C "$seed" push -q "$origin" v1.3.0-rc.2
job_pretag
check "a later candidate on origin, not fetched, fails" rc_is 1
check "(the message names it)" out_has "the newest candidate of 1.3.0 is v1.3.0-rc.2, not below v1.3.0-rc.1"
job_pretag v1.3.0-rc.3
check "rc.3 is above rc.2 but is not the version of the sources" rc_is 1
check "(the message names the metainfo)" out_has "the first <release> of the metainfo is '1.3.0-rc.1', the tag says '1.3.0-rc.3'"
job_pretag v1.3.0-rc.01
check "a candidate number with a leading zero is refused as bad input" rc_is 2
end_case "pre-tag of a candidate: free tag passes; a release of its version or a later candidate on origin fails, other versions do not count"

# The promotion gate: a release X.Y.Z with candidates of X.Y.Z needs the release scripts of the newest candidate.
release_world 5w
git -C "$seed" tag -a v1.3.0-rc.1 -m x "v1.2.3^{commit}"
git -C "$seed" push -q "$origin" v1.3.0-rc.1
job_pretag
check "promotion: a candidate tag that is not in the clone fails" rc_is 1
check "(the message says to fetch the tags)" out_has "the candidate v1.3.0-rc.1 is not in the clone"
git -C "$w/checkout" fetch -q --tags origin
fake_release v1.3.0-rc.1 false KuickShare-x86_64.flatpak prerelease
job_pretag
check "promotion: release.yml and build/ as in the candidate pass" rc_is 0
check "(the message names the candidate)" out_has "v1.3.0 promotes v1.3.0-rc.1"
mkdir -p "$seed/build/release"
echo "changed after the candidate" > "$seed/build/release/publish.sh"
git -C "$seed" add -A
git -C "$seed" commit -q -m "Change a release script"
git -C "$seed" push -q "$origin" main
git -C "$w/checkout" pull -q --ff-only origin main
pre_sha=$(git -C "$w/checkout" rev-parse HEAD)
job_pretag
check "promotion: a changed file of build/ since the candidate fails" rc_is 1
check "(the message says to cut another candidate)" out_has "Cut another candidate"
git -C "$seed" tag -a v1.3.0-rc.2 -m x
git -C "$seed" push -q "$origin" v1.3.0-rc.2
git -C "$w/checkout" fetch -q --tags origin
fake_release v1.3.0-rc.2 false KuickShare-x86_64.flatpak prerelease
job_pretag
check "promotion: it passes again against the newer candidate" rc_is 0
check "(the message names rc.2)" out_has "v1.3.0 promotes v1.3.0-rc.2"
mkdir -p "$seed/.github/workflows"
echo "name: Release" > "$seed/.github/workflows/release.yml"
git -C "$seed" add -A
git -C "$seed" commit -q -m "Change the release workflow"
git -C "$seed" push -q "$origin" main
git -C "$w/checkout" pull -q --ff-only origin main
pre_sha=$(git -C "$w/checkout" rev-parse HEAD)
job_pretag
check "promotion: a changed release.yml since the candidate fails" rc_is 1
echo "unrelated" > "$seed/README.txt"
git -C "$seed" add -A
git -C "$seed" commit -q -m "Another file"
git -C "$seed" push -q "$origin" main
git -C "$w/checkout" pull -q --ff-only origin main
git -C "$seed" tag -a v1.3.0-rc.3 -m x
git -C "$seed" push -q "$origin" v1.3.0-rc.3
git -C "$w/checkout" fetch -q --tags origin
pre_sha=$(git -C "$w/checkout" rev-parse HEAD)
job_pretag
check "promotion: a candidate with no release on GitHub fails" rc_is 1
check "(the message says it cannot be read)" out_has "cannot read the release v1.3.0-rc.3 on GitHub"
fake_release v1.3.0-rc.3 true - prerelease
job_pretag
check "promotion: a candidate whose release is still a draft fails" rc_is 1
check "(the message says it is not published)" out_has "the release v1.3.0-rc.3 is not a published pre-release"
fake_release v1.3.0-rc.3 false -
job_pretag
check "promotion: a candidate whose release is not a pre-release fails" rc_is 1
fake_release v1.3.0-rc.3 false - prerelease
run env -u GH_TOKEN RELEASE_TAG="v$rel_version" GITHUB_SHA="$pre_sha" "$rel/check-version.sh" --pre-tag
check "promotion: an answer of GitHub that cannot be had fails, it does not pass" rc_is 1
run env -u GITHUB_REPOSITORY RELEASE_TAG="v$rel_version" GITHUB_SHA="$pre_sha" "$rel/check-version.sh" --pre-tag
check "promotion: without GITHUB_REPOSITORY it fails" rc_is 1
job_pretag
check "promotion: a candidate cut after the changes and published passes, and a file outside release.yml and build/ does not matter" rc_is 0
end_case "promotion gate of --pre-tag: needs the candidate in the clone, release.yml and build/ unchanged since the newest one, and its release a published pre-release"

# the same gate in tag mode, which is what the validate job of the release runs
job_tag() { run env RELEASE_TAG="$1" GITHUB_SHA="$2" "$rel/check-version.sh"; }
release_world 5y
git -C "$seed" tag -a v1.3.0-rc.1 -m x "v1.2.3^{commit}"
git -C "$seed" tag -a v1.3.0 -m x "$pre_sha"
git -C "$seed" push -q "$origin" v1.3.0-rc.1 v1.3.0
git -C "$w/checkout" fetch -q --tags origin
job_tag v1.3.0 "$pre_sha"
check "tag mode: a candidate with no release on GitHub fails" rc_is 1
check "(the message says it cannot be read)" out_has "cannot read the release v1.3.0-rc.1 on GitHub"
fake_release v1.3.0-rc.1 true - prerelease
job_tag v1.3.0 "$pre_sha"
check "tag mode: a candidate whose release is a draft fails" rc_is 1
fake_release v1.3.0-rc.1 false -
job_tag v1.3.0 "$pre_sha"
check "tag mode: a candidate whose release is not a pre-release fails" rc_is 1
check "(the message says it is not published)" out_has "is not a published pre-release"
fake_release v1.3.0-rc.1 false - prerelease
job_tag v1.3.0 "$pre_sha"
check "tag mode: build/ and release.yml unchanged and the candidate published: the release passes" rc_is 0
check "(the message names the candidate)" out_has "v1.3.0 promotes v1.3.0-rc.1"
drop_tag v1.3.0
mkdir -p "$seed/build/release"
echo "changed after the candidate" > "$seed/build/release/publish.sh"
git -C "$seed" add -A
git -C "$seed" commit -q -m "Change a release script"
git -C "$seed" push -q "$origin" main
git -C "$w/checkout" pull -q --ff-only origin main
changed_sha=$(git -C "$w/checkout" rev-parse HEAD)
git -C "$seed" tag -a v1.3.0 -m x "$changed_sha"
git -C "$seed" push -q "$origin" v1.3.0
git -C "$w/checkout" fetch -q --tags origin
git -C "$w/checkout" checkout -q --detach "$changed_sha"
job_tag v1.3.0 "$changed_sha"
check "tag mode: a changed build/ since the candidate fails" rc_is 1
check "(the message says to cut another candidate)" out_has "Cut another candidate"
end_case "promotion gate in tag mode (the validate job): release scripts unchanged since the candidate and the candidate a published pre-release"

# ---- a candidate end to end on beta: no gh-pages, no Pages, a pre-release that is not the latest ----
candidate_world 80
build_jobs_beta
check "the build exported the beta app ref and no base" same "$(cut -f1 "$w/commits/x86_64/refs.txt" | paste -sd' ')" "base app/$app_id/x86_64/beta"
check "prepare passes, made on an empty repository" rc_is 0
check "(prepare read no gh-pages and listed no release: no call to GitHub)" gh_calls
check "the key is asked to sign the two app refs alone" same "$(cut -f1 "$w/prepared/sign-list.txt" | paste -sd' ')" "app/$app_id/aarch64/beta app/$app_id/x86_64/beta"
check "prepare reports no base" file_has "$w/prepare.gho" "^base_sha=-\$"
job_verify
check "verify passes with the tag v1.3.0-rc.1 and the tarball VERSION 1.3.0" rc_is 0
FAKE_PAGES_STALE=1
export FAKE_PAGES_STALE
job_sign
check "check, sign, finish and check-bundle pass" rc_is 0
check "finish wrote the bundle and no site archive" not test -e "$w/signed/site.tar"
check "finish reported no site hash" not file_has "$w/finish.gho" "^site_sha256="
check "finish built the bundle of the branch beta" file_has "$w/flatpak.log" " $app_id beta\$"
check "check-bundle installed it" file_has "$w/flatpak.log" "^install --user --noninteractive -y --no-deps --no-related --bundle "
job_publish_rc
check "publish exits 0 with no site and a Pages that never updates (it does not poll)" rc_is 0
check "the release is a pre-release with six assets and is not the latest" state_is "prerelease 6 -"
check "the draft was created as a pre-release" file_has "$FAKE_GH_LOG" "^create-prerelease True\$"
check "it was published as a pre-release that is not the latest" file_has "$FAKE_GH_LOG" "^edit-flags prerelease=True latest=false\$"
check "gh-pages is untouched" same "$(pages_head)" "$base_sha"
check "(and gh-pages-previous was not made)" not git -C "$origin" rev-parse -q --verify refs/heads/gh-pages-previous
check "the release notes link the changelog to the previous release" file_has "$FAKE_GH_STATE" "compare/v1.2.2\\.\\.\\.v1.3.0-rc.1"
check "each of the six files was attested for the candidate tag" same "$(grep -c "^attestation verify [^ ]* --repo example/KuickShare --cert-identity https://github.com/example/KuickShare/.github/workflows/release.yml@refs/tags/v1.3.0-rc.1 --source-digest $GITHUB_SHA --source-ref refs/tags/v1.3.0-rc.1 --deny-self-hosted-runners\$" "$FAKE_GH_LOG")" 6
end_case "candidate on beta: build, prepare, sign, finish, check-bundle, verify and publish; a pre-release that is not the latest, gh-pages untouched, no Pages wait"

: > "$FAKE_FLATPAK_LOG"
job_post_publish
check "post-publish of a candidate passes, downloading from the URL of its tag" rc_is 0
check "(it says there is no Flatpak repository to check)" out_has "is a release candidate: it is on no site"
check "it did not add the Flatpak repository or install from it" not file_has "$FAKE_FLATPAK_LOG" "^remote-add "
saved_url=$DOWNLOAD_BASE_URL
DOWNLOAD_BASE_URL=https://github.example/$GITHUB_REPOSITORY/releases/latest/download
export DOWNLOAD_BASE_URL
job_post_publish
check "post-publish refuses the releases/latest/download URL for a candidate" rc_is 2
check "(the message names the URL it wants)" out_has "must end with /releases/download/v1.3.0-rc.1"
DOWNLOAD_BASE_URL=$saved_url
export DOWNLOAD_BASE_URL
with_branch unset job_post_publish
check "post-publish refuses a candidate tag with the branch stable" rc_is 2
check "(the message says so)" out_has "is on the Flatpak branch beta, but KUICKSHARE_FLATPAK_BRANCH makes it stable"
with_branch unset job_check_bundle
check "a stable check of the beta bundle refuses the beta ref" rc_is 2
check "(the message names the refs)" out_has "is not app/$app_id/x86_64/stable"
end_case "post-publish of a candidate: downloads from its tag, checks no site; refuses the latest URL and the wrong branch"

# ---- the branch is never guessed: the other branch, an empty value, a base ----
candidate_world 81
build_jobs_beta
with_branch unset job_prepare
check "a beta ref in a stable run is refused as bad input" rc_is 2
check "(the message names the refs it wants)" out_has "is not app/$app_id/x86_64/stable, the only ref a release exports"
with_branch "" job_prepare
check "an empty branch is refused as bad input" rc_is 2
check "(the message says what it accepts)" out_has "KUICKSHARE_FLATPAK_BRANCH must be stable or beta, not ''"
with_branch alpha job_prepare
check "another branch is refused as bad input" rc_is 2
git clone -q --depth 1 --branch gh-pages "file://$origin" "$w/pages-clone"
ostree --repo="$w/pages-clone/repo" fake-commit "app/$app_id/x86_64/beta" "built on gh-pages" > /dev/null
run "$rel/export-flatpak-commits.sh" "$w/pages-clone" "$w/commits-clone"
check "a candidate built on a clone of gh-pages is refused at the export" rc_is 2
check "(the message says it is a clone)" out_has "is a clone of gh-pages: a release candidate is built on an empty directory"
rm -rf "$w/x"
mkdir "$w/x"
tar -xf "$w/commits/x86_64/flatpak-commits.tar" -C "$w/x"
printf 'base\t%s\n' "$base_sha" > "$w/x/refs.txt.new"
sed 1d "$w/x/refs.txt" >> "$w/x/refs.txt.new"
mv "$w/x/refs.txt.new" "$w/x/refs.txt"
tar --sort=name --owner=0 --group=0 --numeric-owner -C "$w/x" -cf "$w/commits/x86_64/flatpak-commits.tar" repo refs.txt
cp "$w/x/refs.txt" "$w/commits/x86_64/refs.txt"
job_prepare
check "a refs.txt with a base is refused for a candidate" rc_is 2
check "(the message says so)" out_has "refs.txt has a base: a release candidate is built on no published repository"
make_world 82
build_jobs
with_branch beta job_prepare
check "a stable ref in a candidate run is refused as bad input" rc_is 2
check "(the message says it has a base: the stable build was made on gh-pages)" out_has "refs.txt has a base"
end_case "branch: a beta ref in a stable run, a stable ref in a beta run, an empty or other value, a clone of gh-pages and a base in refs.txt are refused"

# ---- publish: the kind of the release must match the tag ----
candidate_world 83
build_jobs_beta
job_verify
job_sign
check "the candidate is signed and checked" rc_is 0
job_publish_rc SITE_TAR="$w/signed/KuickShare-x86_64.flatpak" EXPECT_SITE_SHA256=0 SITE_BASE_SHA=-
check "publish refuses the site inputs for a candidate as bad input" rc_is 2
check "(the message says a candidate has no site)" out_has "is a release candidate and has no site"
check "and made no call to GitHub" gh_calls
fake_release v1.3.0-rc.1 true -
job_publish_rc
check "a release of a candidate tag that is not a pre-release is refused" rc_is 1
check "(the message says what the tag needs)" out_has "needs prerelease=true"
check "and uploaded nothing" not file_has "$FAKE_GH_LOG" "^upload "
check "and the release stays as it was" state_is "draft 0 -"
fake_release v1.3.0-rc.1 true - prerelease
job_publish_rc
check "a draft that is a pre-release is completed" rc_is 0
check "it is a published pre-release, not the latest" state_is "prerelease 6 -"
job_publish_rc
check "a rerun after the publication passes" rc_is 0
check "(the flags were set again: pre-release, not the latest)" same "$(gh_count 'edit-flags prerelease=True latest=false')" 2
check "(nothing was uploaded twice)" same "$(gh_count 'upload KuickShare-x86_64.AppImage')" 1
for bad in v1.3.0-rc.0 v1.3.0-rc.01; do
    run env RELEASE_TAG="$bad" "$rel/verify-assets.sh" "$w/assets"
    check "verify-assets refuses $bad as bad input" rc_is 2
    job_publish_rc RELEASE_TAG="$bad"
    check "publish refuses $bad as bad input" rc_is 2
    with_tag "$bad" job_post_publish
    check "post-publish refuses $bad as bad input" rc_is 2
done
with_tag v1.3.0 job_post_publish
check "post-publish refuses a release tag when the branch says beta" rc_is 2
check "(the message says so)" out_has "is on the Flatpak branch stable, but KUICKSHARE_FLATPAK_BRANCH makes it beta"
make_world 84
build_jobs
job_verify
job_sign
fake_release v1.2.3 true - prerelease
job_publish
check "a release whose draft is a pre-release is refused" rc_is 1
check "(the message says what the tag needs)" out_has "needs prerelease=false"
check "and the gh-pages push did not happen" same "$(pages_head)" "$base_sha"
end_case "publish: the site inputs of a candidate, and a pre-release flag that is not the one of the tag, are refused; a candidate completes and reruns"

# ---- the key signs the app ref of a candidate alone ----
candidate_world 85
build_jobs_beta
sl=$w/prepared/sign-list.txt
printf 'appstream2/x86_64\t%064d\n' 0 >> "$sl"
sed -i '/^signlist_sha256=/d' "$w/prepare.gho"
echo "signlist_sha256=$(sha256_of "$sl")" >> "$w/prepare.gho"
job_check
check "--check refuses an appstream ref on the sign list of a candidate, with the list re-pinned" rc_is 2
check "(the message names the ref)" out_has "sign list: bad ref 'appstream2/x86_64'"
job_prepare
job_check
check "the sign list of the candidate as prepare made it passes --check" rc_is 0
printf 'appstream2/x86_64\t%064d\n' 0 >> "$w/checked/sign-list.txt"
unpack_pinned "$(out_of "$w/check.gho" checked_sha256)" "$(sha256_of "$w/checked/sign-list.txt")"
check "--unpack refuses it too, with the list re-pinned" rc_is 2
check "(the message names the ref)" out_has "sign list: bad ref 'appstream2/x86_64'"
job_prepare
job_sign
check "a candidate is signed, checked and finished as prepare made it" rc_is 0
printf 'appstream2/x86_64\t%064d\n' 0 >> "$w/prepared/sign-list.txt"
sed -i '/^signlist_sha256=/d' "$w/prepare.gho"
echo "signlist_sha256=$(sha256_of "$w/prepared/sign-list.txt")" >> "$w/prepare.gho"
job_finish
check "finish refuses it too, with the list re-pinned" rc_is 2
check "(the message names the ref)" out_has "sign list: bad ref 'appstream2/x86_64'"
end_case "candidate sign list: an appstream ref is refused by --check, --unpack and finish even when its hash is pinned"

# ---- a candidate that is the latest release ----
candidate_world 86
build_jobs_beta
job_verify
job_sign
fake_release v1.3.0-rc.1 true - prerelease
python3 -I -c 'import json, sys; s = json.load(open(sys.argv[1])); s["latest"] = s["releases"][-1]["id"]; json.dump(s, open(sys.argv[1], "w"))' "$FAKE_GH_STATE"
job_publish_rc
check "publish fails when the candidate is the latest release, as a GitHub that made it so would" rc_is 1
check "(the message says it must stay a pre-release)" out_has "is the latest release: it must stay a pre-release"
job_post_publish
check "post-publish fails on it too" rc_is 1
check "(the message says so)" out_has "is the latest release: it must stay a pre-release"
end_case "a candidate that GitHub made the latest release is refused by publish and post-publish"

# ---- 19. two arches: the first release with aarch64, on a gh-pages that has x86_64 only ----
full_release 90
check "publish exits 0" rc_is 0
check "the release has six assets (five files and SHA256SUMS) and is the latest" state_is "published 6 latest"
check "the sign list has the two app refs and the four appstream refs, and nothing else" same "$(cut -f1 "$w/prepared/sign-list.txt" | paste -sd' ')" "app/$app_id/aarch64/stable app/$app_id/x86_64/stable appstream/aarch64 appstream/x86_64 appstream2/aarch64 appstream2/x86_64"
check "the legacy Locale head of gh-pages is unchanged" same "$(pages_file "repo/refs/heads/runtime/$app_id.Locale/x86_64/stable")" "$(ostree --repo="$site/repo" rev-parse "runtime/$app_id.Locale/x86_64/stable")"
check "(the legacy Debug head too)" same "$(pages_file "repo/refs/heads/runtime/$app_id.Debug/x86_64/stable")" "$(ostree --repo="$site/repo" rev-parse "runtime/$app_id.Debug/x86_64/stable")"
check "gh-pages has no legacy head of aarch64" not git -C "$origin" cat-file -e "refs/heads/gh-pages:repo/refs/heads/runtime/$app_id.Locale/aarch64/stable"
check "gh-pages has the aarch64 app head, the one the aarch64 leg built" same "$(pages_file "repo/refs/heads/app/$app_id/aarch64/stable")" "$(awk -F'\t' '$1 ~ /^app\// { print $2 }' "$w/commits/aarch64/refs.txt")"
rm -rf "$w/s"
mkdir "$w/s"
tar -xf "$w/signed/site.tar" -C "$w/s"
check "the aarch64 ref is new: it has no parent" not ostree --repo="$w/s/repo" rev-parse "app/$app_id/aarch64/stable^"
check "the x86_64 ref continues the published commit" same "$(ostree --repo="$w/s/repo" rev-parse "app/$app_id/x86_64/stable^")" "$(ostree --repo="$site/repo" rev-parse "app/$app_id/x86_64/stable")"
check "SHA256SUMS lists the five files in the order of release_files" same "$(awk '{ print $2 }' "$w/assets/SHA256SUMS" | paste -sd' ')" "KuickShare-x86_64.AppImage KuickShare-x86_64.AppImage.zsync KuickShare-x86_64.tar.gz KuickShare-x86_64.flatpak KuickShare-aarch64.flatpak"
check "both bundles were uploaded once" same "$(gh_count 'upload KuickShare-x86_64.flatpak')$(gh_count 'upload KuickShare-aarch64.flatpak')" 11
: > "$FAKE_FLATPAK_LOG"
job_post_publish
check "post-publish passes on the x86_64 leg" rc_is 0
run env KUICKSHARE_FLATPAK_ARCH=aarch64 FAKE_FLATPAK_DEFAULT_ARCH=aarch64 "$rel/post-publish.sh"
check "post-publish passes on the aarch64 leg, on a host of that arch" rc_is 0
check "(it installed the aarch64 ref from Pages)" file_has "$w/flatpak.log" "^install --user --noninteractive -y --no-deps --no-related kuickshare app/$app_id/aarch64/stable\$"
check "(and the x86_64 leg the x86_64 ref)" file_has "$w/flatpak.log" "^install --user --noninteractive -y --no-deps --no-related kuickshare app/$app_id/x86_64/stable\$"
end_case "two-arch release on an x86_64-only gh-pages: two app refs and four appstream refs signed, legacy heads unchanged, six assets, SHA256SUMS of five files in order, both post-publish legs"

# ---- 19b. a second two-arch release continues the parents of both arches ----
full_release 91
first_x=$(awk -F'\t' '$1 ~ /^app\// { print $2 }' "$w/commits/x86_64/refs.txt")
first_a=$(awk -F'\t' '$1 ~ /^app\// { print $2 }' "$w/commits/aarch64/refs.txt")
sed -i 's/^version = "1.2.3"/version = "1.2.4"/' "$seed/Cargo.toml"
sed -i 's/VERSION 1.2.3/VERSION 1.2.4/' "$seed/src/shell/CMakeLists.txt"
sed -i 's/<release version="1.2.3"/<release version="1.2.4"/' "$seed/data/$app_id.metainfo.xml"
git -C "$seed" add -A
git -C "$seed" commit -q -m "Release 1.2.4"
git -C "$seed" tag -a v1.2.4 -m v1.2.4
git -C "$seed" push -q "$origin" main v1.2.4
git -C "$w/checkout" pull -q --ff-only origin main
git -C "$w/checkout" fetch -q --tags origin
RELEASE_TAG=v1.2.4
GITHUB_SHA=$(git -C "$w/checkout" rev-parse HEAD)
export RELEASE_TAG GITHUB_SHA
base_sha=$(pages_head)
rm -rf "$w/commits" "$w/dist"
for a in $arches; do build_leg "$a" "built 1.2.4"; done
check "the aarch64 leg exports on top of the published aarch64 commit" same "$(awk -F'\t' '$1 ~ /^app\// { print $3 }' "$w/commits/aarch64/refs.txt")" "$first_a"
make_assets "$w/dist" 1.2.4
job_prepare
job_validate
check "the second release passes validate" rc_is 0
job_verify
job_sign
check "the second release is signed, finished and checked on both arches" rc_is 0
check "the sign list has the two app refs and the four appstream refs" same "$(cut -f1 "$w/prepared/sign-list.txt" | paste -sd' ')" "app/$app_id/aarch64/stable app/$app_id/x86_64/stable appstream/aarch64 appstream/x86_64 appstream2/aarch64 appstream2/x86_64"
job_publish
check "publish exits 0" rc_is 0
check "the release v1.2.4 is published with six assets and is the latest" state_is "published 6 latest"
rm -rf "$w/s"
mkdir "$w/s"
tar -xf "$w/signed/site.tar" -C "$w/s"
check "the new x86_64 commit continues the first release's" same "$(ostree --repo="$w/s/repo" rev-parse "app/$app_id/x86_64/stable^")" "$first_x"
check "the new aarch64 commit continues the first release's" same "$(ostree --repo="$w/s/repo" rev-parse "app/$app_id/aarch64/stable^")" "$first_a"
end_case "a second two-arch release continues the parent of each arch"

# ---- 19c. a missing leg: no archive, no refs.txt, an empty pin ----
make_world 92
build_jobs
job_verify
job_sign
check "the honest run passes" rc_is 0
cp -a "$w/commits" "$w/leg-no-dir"
rm -rf "$w/leg-no-dir/aarch64"
check "no aarch64 folder: --check, --unpack and finish exit 2" same "$(rcs_with_dir "$w/leg-no-dir")" "2 2 2"
check "(the message names the release arches)" out_has "not exactly the release arches 'aarch64 x86_64'"
cp -a "$w/commits" "$w/leg-no-refs"
rm "$w/leg-no-refs/aarch64/refs.txt"
check "no aarch64 refs.txt: --check, --unpack and finish exit 2" same "$(rcs_with_dir "$w/leg-no-refs")" "2 2 2"
check "(the message says which)" out_has "leg-no-refs/aarch64 has no refs.txt"
check "an empty pin of the aarch64 refs.txt: --check, --unpack and finish exit 2" same "$(rcs_with_dir "$w/commits" "$(sha256_of "$w/commits/x86_64/refs.txt")" "")" "2 2 2"
check "(the message names the variable)" out_has "EXPECT_REFS_SHA256_AARCH64 must be the hash"
cp -a "$w/commits" "$w/leg-no-tar"
rm "$w/leg-no-tar/aarch64/flatpak-commits.tar"
run "$rel/prepare-flatpak-repo.sh" "$w/leg-no-tar" "$w/prepared-x"
check "prepare refuses a folder without the aarch64 archive" rc_is 2
check "(the message names the file)" out_has "leg-no-tar/aarch64/flatpak-commits.tar does not exist"
run env EXPECT_COMMITS_SHA256_AARCH64= "$rel/prepare-flatpak-repo.sh" "$w/commits" "$w/prepared-x"
check "prepare refuses an empty pin of the aarch64 archive" rc_is 2
check "nothing was prepared by the refusals" not test -e "$w/prepared-x/prepared.tar"
end_case "missing aarch64 leg: no folder, no refs.txt, an empty pin exit 2 in --check, --unpack and finish; no archive and an empty archive pin exit 2 in prepare"

# ---- 19d. the wrong arch in a leg ----
make_world 93
build_jobs
job_verify
job_sign
check "the honest run passes" rc_is 0
cp -a "$w/commits" "$w/leg-wrong"
sed -i 's|/aarch64/|/x86_64/|' "$w/leg-wrong/aarch64/refs.txt"
check "an aarch64 refs.txt that names the x86_64 ref: --check, --unpack and finish exit 2" same "$(rcs_with_dir "$w/leg-wrong" "$(sha256_of "$w/commits/x86_64/refs.txt")" "$(sha256_of "$w/leg-wrong/aarch64/refs.txt")")" "2 2 2"
check "(the message names the ref it wants)" out_has "is not app/$app_id/aarch64/stable, the only ref a release exports for aarch64"
rm -rf "$w/leg-swap"
mkdir "$w/leg-swap"
cp -a "$w/commits/aarch64" "$w/leg-swap/x86_64"
cp -a "$w/commits/x86_64" "$w/leg-swap"/aarch64
check "the folders of the two arches swapped, with their own pins: --check, --unpack and finish exit 2" same "$(rcs_with_dir "$w/leg-swap" "$(sha256_of "$w/leg-swap/x86_64/refs.txt")" "$(sha256_of "$w/leg-swap/aarch64/refs.txt")")" "2 2 2"
check "(the message names the ref it wants)" out_has "is not app/$app_id/x86_64/stable, the only ref a release exports for x86_64"
# an archive of aarch64 that carries the x86_64 commit: its refs.txt is the pinned one, so only the content of the archive is wrong
cp -a "$w/commits" "$w/leg-tar"
cp "$w/commits/x86_64/flatpak-commits.tar" "$w/leg-tar/aarch64/flatpak-commits.tar"
run env EXPECT_COMMITS_SHA256_AARCH64="$(sha256_of "$w/leg-tar/aarch64/flatpak-commits.tar")" "$rel/prepare-flatpak-repo.sh" "$w/leg-tar" "$w/prepared-x"
check "prepare refuses an aarch64 archive that is the x86_64 one (a hash mismatch, exit 1)" rc_is 1
check "(the message names the refs.txt of the aarch64 build)" out_has "the refs.txt of the aarch64 build is not the one the earlier job produced"
# the same with the refs.txt of aarch64 in it, so that the pins hold: only the commits are of the wrong arch
rm -rf "$w/x"
mkdir "$w/x"
tar -xf "$w/commits/x86_64/flatpak-commits.tar" -C "$w/x"
cp "$w/commits/aarch64/refs.txt" "$w/x/refs.txt"
tar --sort=name --owner=0 --group=0 --numeric-owner -C "$w/x" -cf "$w/leg-tar/aarch64/flatpak-commits.tar" repo refs.txt
run env EXPECT_COMMITS_SHA256_AARCH64="$(sha256_of "$w/leg-tar/aarch64/flatpak-commits.tar")" "$rel/prepare-flatpak-repo.sh" "$w/leg-tar" "$w/prepared-x"
check "prepare refuses an aarch64 archive whose repository has the x86_64 commit under the aarch64 refs.txt" rc_fails
check "nothing was prepared" not test -e "$w/prepared-x/prepared.tar"
check "nothing was signed by the refusals" not test -e "$w/signed-x/site.tar"
end_case "wrong arch: an aarch64 refs.txt naming the x86_64 ref, swapped folders and an aarch64 archive with the x86_64 commit are refused, nothing is signed"

# ---- 19e. legs on different bases ----
make_world 94
build_jobs
job_verify
job_sign
check "the honest run passes" rc_is 0
git clone -q "file://$origin" "$w/other"
git -C "$w/other" checkout -q gh-pages
echo other > "$w/other/other.txt"
git -C "$w/other" add -A
git -C "$w/other" commit -q -m "Another release"
git -C "$w/other" push -q origin gh-pages
build_leg aarch64
refs_pins
commits_pins
check "the aarch64 leg started from another gh-pages commit than the x86_64 leg" not same "$(sed -n 's/^base\t//p' "$w/commits/aarch64/refs.txt")" "$(sed -n 's/^base\t//p' "$w/commits/x86_64/refs.txt")"
check "--check, --unpack and finish exit 3" same "$(rcs_with_dir "$w/commits")" "3 3 3"
check "(the message says the legs saw different gh-pages)" out_has "they saw different gh-pages"
run "$rel/prepare-flatpak-repo.sh" "$w/commits" "$w/prepared-x"
check "prepare exits 3" rc_is 3
check "(the message says so)" out_has "they saw different gh-pages"
end_case "legs on different gh-pages bases: prepare, --check, --unpack and finish exit 3"

# ---- 19f. an arch outside the release on the sign list or among the heads ----
make_world 95
build_jobs
job_verify
job_sign
check "the honest run passes" rc_is 0
printf 'appstream/riscv64\t%064d\n' 0 >> "$w/checked/sign-list.txt"
unpack_pinned "$(out_of "$w/check.gho" checked_sha256)" "$(sha256_of "$w/checked/sign-list.txt")"
check "--unpack refuses appstream/riscv64 on the sign list, with the list re-pinned" rc_is 2
check "(the message names the ref)" out_has "sign list: bad ref 'appstream/riscv64'"
printf 'appstream/riscv64\t%064d\n' 0 >> "$w/prepared/sign-list.txt"
sed -i '/^signlist_sha256=/d' "$w/prepare.gho"
echo "signlist_sha256=$(sha256_of "$w/prepared/sign-list.txt")" >> "$w/prepare.gho"
job_check
check "finish refuses it too" rc_is 2
check "(the message names the ref)" out_has "sign list: bad ref 'appstream/riscv64'"
job_check
check "--check refuses it too" rc_is 2
make_world 96
build_jobs
rm -rf "$w/prepared.orig"
cp -a "$w/prepared" "$w/prepared.orig"
cp "$w/prepare.gho" "$w/prepare.gho.orig"
app_commit=$(awk -F'\t' '$1 ~ /^app\// { print $2 }' "$w/commits/x86_64/refs.txt")
tamper_prepared "mkdir -p refs/heads/app/$app_id/riscv64; printf '%s\n' $app_commit > refs/heads/app/$app_id/riscv64/stable"
job_check
check "--check refuses a head of an app ref of riscv64" rc_is 1
check "(the message says it is on no sign list)" out_has "not on the sign list"
rm -rf "$w/prepared"
cp -a "$w/prepared.orig" "$w/prepared"
cp "$w/prepare.gho.orig" "$w/prepare.gho"
tamper_prepared "mkdir -p refs/heads/runtime/$app_id.Locale/aarch64; printf '%s\n' $app_commit > refs/heads/runtime/$app_id.Locale/aarch64/stable"
job_check
check "--check refuses a legacy Locale head of aarch64, which gh-pages never had" rc_is 1
check "(the message says it is on no sign list)" out_has "not on the sign list"
end_case "an arch outside the release: appstream/riscv64 on the sign list exits 2, an app head of riscv64 and a Locale head of aarch64 exit 1"

# ---- 19g. finish installs the refs of the arches its host runs, and checks the signatures of all ----
make_world 97
build_jobs
job_verify
: > "$FAKE_FLATPAK_LOG"
: > "$FAKE_OSTREE_LOG"
job_sign
check "finish passes on an x86_64 host" rc_is 0
check "the client installed the x86_64 ref" file_has "$w/flatpak.log" "^install --user --noninteractive -y --no-deps --no-related --no-deploy verify app/$app_id/x86_64/stable\$"
check "it did not install the aarch64 ref" not file_has "$w/flatpak.log" "^install .*--no-deploy verify app/$app_id/aarch64/stable"
check "finish says why" file_has "$w/sign.out" "app/$app_id/aarch64/stable is not installed here: this host does not run aarch64"
check "the ostree pull with signature checks still covers the aarch64 ref" file_has "$FAKE_OSTREE_LOG" "^pull --untrusted chk .*app/$app_id/aarch64/stable"
check "(and the x86_64 ref)" file_has "$FAKE_OSTREE_LOG" "^pull --untrusted chk .*app/$app_id/x86_64/stable"
check "finish still built the bundle of both arches" test -f "$w/signed/KuickShare-x86_64.flatpak" -a -f "$w/signed/KuickShare-aarch64.flatpak"
: > "$FAKE_FLATPAK_LOG"
FAKE_FLATPAK_SUPPORTED_ARCHES="x86_64 aarch64"
export FAKE_FLATPAK_SUPPORTED_ARCHES
job_finish
check "finish passes on a host that runs both arches" rc_is 0
check "it installed the aarch64 ref there" file_has "$w/flatpak.log" "^install --user --noninteractive -y --no-deps --no-related --no-deploy verify app/$app_id/aarch64/stable\$"
FAKE_FLATPAK_SUPPORTED_ARCHES=riscv64
export FAKE_FLATPAK_SUPPORTED_ARCHES
job_finish
check "finish fails on a host that runs none of the release arches" rc_is 1
check "(the message says so)" out_has "no app ref was installed: this host runs none of the release arches"
FAKE_FLATPAK_SUPPORTED_ARCHES=
export FAKE_FLATPAK_SUPPORTED_ARCHES
end_case "finish on an x86_64 host installs the x86_64 ref only and still pulls the aarch64 ref with signature checks; on a host of both arches it installs both; on a host of neither it fails"

# ---- 19h. check-bundle with the bundle of the other arch ----
make_world 98
build_jobs
job_verify
job_sign
check "the honest run passes" rc_is 0
cb_arch=aarch64
job_check_bundle "$w/signed/KuickShare-x86_64.flatpak"
check "the aarch64 check refuses the x86_64 bundle" rc_is 1
check "(it names the listed commit)" out_has "not the listed app commit"
cb_arch=x86_64
job_check_bundle "$w/signed/KuickShare-aarch64.flatpak"
check "the x86_64 check refuses the aarch64 bundle" rc_is 1
cb_arch=aarch64
job_check_bundle
check "the aarch64 bundle passes the aarch64 check, on an aarch64 host" rc_is 0
cb_arch=x86_64
end_case "check-bundle: the bundle of the other arch is refused, each bundle passes its own arch's check"

# ---- 19i. a missing or wrong aarch64 bundle ----
make_world 99
build_jobs
job_verify
job_sign
check "the honest run passes" rc_is 0
rm "$w/assets/KuickShare-aarch64.flatpak"
rm -f "$w/assets/SHA256SUMS"
run "$rel/verify-assets.sh" "$w/assets"
check "verify refuses a release without the aarch64 bundle" rc_is 1
check "(the message says the set is wrong)" out_has "wrong set of files"
cp "$w/dist/KuickShare-aarch64.flatpak" "$w/assets/"
cp "$w/dist/KuickShare-x86_64.flatpak" "$w/assets/KuickShare-aarch64.flatpak"
run "$rel/verify-assets.sh" "$w/assets"
check "verify refuses an aarch64 bundle that is not the one finish reported" rc_is 1
check "(the message names the file)" out_has "KuickShare-aarch64.flatpak has SHA-256"
cp "$w/dist/KuickShare-aarch64.flatpak" "$w/assets/"
run "$rel/verify-assets.sh" "$w/assets"
check "verify passes again with the right bundle" rc_is 0
rm "$w/assets/KuickShare-aarch64.flatpak"
job_publish
check "publish refuses a set without the aarch64 bundle" rc_fails
check "and made no call to GitHub" gh_calls
cp "$w/dist/KuickShare-x86_64.flatpak" "$w/assets/KuickShare-aarch64.flatpak"
job_publish
check "publish refuses a wrong aarch64 bundle" rc_fails
check "(SHA256SUMS no longer matches)" out_has "does not match"
check "and made no call to GitHub" gh_calls
end_case "a missing or wrong aarch64 bundle: verify exits 1, publish refuses before any call to GitHub"

# ---- 18. no secret anywhere ----
leaks=$keys/leaks
: > "$leaks"
for k in a b; do
    cat "$keys/$k/grips" >> "$leaks"
    sed -n '3p' "$keys/$k/secret.asc" >> "$leaks"
done
sed -i '/^$/d' "$leaks"
echo "-----BEGIN PGP PRIVATE KEY BLOCK" >> "$leaks"
check "the key material to look for exists" test "$(wc -l < "$leaks")" -ge 5
check "no private key block, keygrip or key material in any output, log or artifact" not grep -rqaF -f "$leaks" --exclude-dir=keys "$work"
check "no keyring or scratch directory is left in any RUNNER_TEMP" test -z "$(find "$work"/w*/runner-temp -mindepth 1 -maxdepth 1)"
check "the log of everything is not empty" test -s "$work/all.log"
end_case "no private key block, keygrip or key material in outputs, logs, artifacts; no keyring left"

echo "# $passed/$total passed"
[ "$failed" -eq 0 ] && [ "$n" -eq "$total" ]
