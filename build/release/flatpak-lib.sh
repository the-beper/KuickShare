# shellcheck shell=sh disable=SC2154
# Sourced by prepare-flatpak-repo.sh, sign-flatpak-repo.sh and finish-flatpak-repo.sh, which set $me (their name, for the
# messages) and $tmp (their scratch directory, needed by the checks that list files) before they call anything here; by
# export-flatpak-commits.sh, which sets $me only (it calls fail and bad_input, not the checks that need $tmp); and by
# build/flatpak/write-site-files.sh and build/flatpak/build-flatpak.sh, which set neither and only read $app_id and $branch.
tab=$(printf '\t')
# Seconds a new commit may be dated ahead of the clock of the job that checks it (clock skew between runners). A signed commit
# dated far ahead would stay the newest in a client's history for as long (inferred), so the margin is small.
commit_future_margin=3600
fail() { echo "$me: $*" >&2; exit 1; }
bad_input() { echo "${me:-flatpak-lib}: $*" >&2; exit 2; }
stale() { echo "$me: stale base: $*" >&2; exit 3; }
# The only ref of an arch a release exports and signs (besides the appstream refs of a stable release), and the grep -E patterns
# matching the refs of every release arch.
# KUICKSHARE_FLATPAK_BRANCH names the branch and every check follows it, so a run of one branch refuses the ref of the other: stable
# (a release, on gh-pages) or beta (a release candidate: a repository of its own, built on no gh-pages and published nowhere but in
# the bundle). Unset means stable; set and empty is refused, so a workflow output that got lost cannot turn a candidate into a release.
# The Locale and Debug extensions that earlier releases signed are still on gh-pages (the Debug head at the 1.11.1 commit): they stay
# there signed and unchanged (check_pages_base refuses to drop a ref), so check_repo_paths allows their heads (legacy_heads_re).
app_id=io.github.the_beper.KuickShare
# The arches a release builds, signs and publishes, one Flatpak bundle each. The matrices of release.yml list the same arches
# (tests/ci/test_release_workflow.py checks it).
release_arches="x86_64 aarch64"
branch=${KUICKSHARE_FLATPAK_BRANCH-stable}
case $branch in
    stable | beta) ;;
    *) bad_input "KUICKSHARE_FLATPAK_BRANCH must be stable or beta, not '$branch'" ;;
esac
app_ref_of() { printf 'app/%s/%s/%s\n' "$app_id" "$1" "$branch"; }
arches_re=$(printf '%s' "$release_arches" | tr ' ' '|')
app_refs_re=$(printf '%s' "app/$app_id/($arches_re)/$branch" | sed 's/[.]/\\./g')
appstream_refs_re="appstream2?/($arches_re)"
# gh-pages never held another arch than x86_64, so this pattern does not follow release_arches.
legacy_heads_re=$(printf '%s' "runtime/$app_id.(Locale|Debug)/x86_64/$branch" | sed 's/[.]/\\./g')

# need_arch: the arch of a job that handles one (the export, the check of the bundle, post-publish), from KUICKSHARE_FLATPAK_ARCH:
# sets $arch and $app_ref, the app ref of that arch. There is no default, so an arch that got lost cannot turn into x86_64 quietly.
# shellcheck disable=SC2034 # $arch and $app_ref are read by the scripts that source this file
need_arch() {
    arch=${KUICKSHARE_FLATPAK_ARCH:-}
    [ -n "$arch" ] || bad_input "KUICKSHARE_FLATPAK_ARCH is not set"
    na_known=
    for na_a in $release_arches; do [ "$arch" != "$na_a" ] || na_known=1; done
    [ -n "$na_known" ] || bad_input "KUICKSHARE_FLATPAK_ARCH is '$arch', not one of: $release_arches"
    app_ref=$(app_ref_of "$arch")
}

# need_host_arch: the host is of the arch need_arch set, for a job that installs that arch's Flatpak natively. GH_TOKEN is unset
# for flatpak (post-publish still holds it here).
need_host_arch() {
    nh_host=$(env -u GH_TOKEN flatpak --default-arch) || bad_input "flatpak --default-arch failed"
    [ "$nh_host" = "$arch" ] || bad_input "this host's default arch is $nh_host, not $arch: the bundle must be installed natively"
}

# need_pin NAME ARCH: sets $pin to NAME_<ARCH in capitals> (EXPECT_REFS_SHA256_X86_64): the hash a build job reported, 64 hex digits;
# anything else, a missing pin included, exits 2.
need_pin() {
    np_name=$1_$(printf '%s' "$2" | tr 'a-z' 'A-Z')
    eval "pin=\${$np_name:-}"
    printf '%s\n' "$pin" | grep -Eq '^[0-9a-f]{64}$' || bad_input "$np_name must be the hash the earlier job reported (64 hex digits, not empty)"
}

# only_arch_dirs DIR: DIR holds one entry for every release arch and nothing else, so a lost or an extra arch is refused.
only_arch_dirs() {
    od_have=$(find "$1" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort | tr '\n' ' ')
    od_want=$(printf '%s\n' $release_arches | LC_ALL=C sort | tr '\n' ' ')
    [ "$od_have" = "$od_want" ] || bad_input "$1 holds '${od_have% }', not exactly the release arches '${od_want% }'"
    for od_arch in $release_arches; do [ -d "$1/$od_arch" ] || bad_input "$1/$od_arch is not a folder"; done
}

# The steps that read what other jobs made run without the signing key; an environment that has it is a mistake in the
# workflow, so they refuse to start.
no_secret() {
    [ -z "${FLATPAK_GPG_PRIVATE_KEY:-}" ] || bad_input "FLATPAK_GPG_PRIVATE_KEY is set: this step reads data from other jobs and must run without the secret"
}

# check_sha256 FILE EXPECTED WHAT
check_sha256() {
    [ "$(sha256sum "$1" | cut -d' ' -f1)" = "$2" ] || fail "$3 is not the one the earlier job produced"
}

# tar_safe TAR PREFIX: every member is a plain file or a directory inside PREFIX/ (or PREFIX itself, or one of the plain
# files named in the rest of the arguments): no absolute path, no .., no link or device. A link in an archive that a job
# made could point anywhere once extracted.
tar_safe() {
    tar_file=$1
    tar_prefix=$2
    shift 2
    # --quoting-style=escape: a name with a newline or a backslash is listed with a backslash, and refused below.
    tar --quoting-style=escape -tf "$tar_file" > "$tmp/tar.names" 2> /dev/null || bad_input "$tar_file is not a readable archive"
    if grep -Evq '^[A-Za-z0-9._/-]+$' "$tmp/tar.names"; then
        bad_input "$(basename "$tar_file") has a member name with characters outside A-Z a-z 0-9 . _ / -"
    fi
    tar_allowed="^($tar_prefix(/|\$)"
    for extra in "$@"; do tar_allowed="$tar_allowed|$(printf '%s' "$extra" | sed 's/[.]/\\./g')\$"; done
    tar_allowed="$tar_allowed)"
    if grep -Evq "$tar_allowed" "$tmp/tar.names" || grep -Eq '(^/|(^|/)\.\.(/|$))' "$tmp/tar.names"; then
        bad_input "$(basename "$tar_file") has files other than $tar_prefix/ $*"
    fi
    if tar -tvf "$tar_file" | cut -c1 | grep -qv '[-d]'; then
        bad_input "$(basename "$tar_file") has a member that is not a plain file or a directory (link, device)"
    fi
}

# read_refs FILE ARCH: checks the refs.txt export-flatpak-commits.sh wrote (a base line, then the app ref of ARCH, its new commit
# and its parent), sets $base and writes the refs, one per line, to $tmp/ref.names.
read_refs() {
    rr_ref=$(app_ref_of "$2")
    base=$(awk -F'\t' '$1 == "base" { print $2 }' "$1")
    printf '%s\n' "$base" | grep -Eq '^(-|[0-9a-f]{40})$' || bad_input "refs.txt has no valid base"
    [ "$branch" = stable ] || [ "$base" = - ] || bad_input "refs.txt has a base: a release candidate is built on no published repository"
    : > "$tmp/ref.names"
    while IFS=$tab read -r ref commit parent; do
        [ "$ref" != base ] || continue
        [ "$ref" = "$rr_ref" ] || bad_input "refs.txt: '$ref' is not $rr_ref, the only ref a release exports for $2"
        printf '%s\n' "$commit" | grep -Eq '^[0-9a-f]{64}$' || bad_input "refs.txt: bad commit for $ref"
        printf '%s\n' "$parent" | grep -Eq '^(-|[0-9a-f]{64})$' || bad_input "refs.txt: bad parent for $ref"
        printf '%s\n' "$ref" >> "$tmp/ref.names"
    done < "$1"
    [ -s "$tmp/ref.names" ] || bad_input "refs.txt lists no ref"
    [ -z "$(sort "$tmp/ref.names" | uniq -d)" ] || bad_input "refs.txt lists a ref twice"
}

# read_refs_dir DIR: the refs.txt of every release arch, DIR/<arch>/refs.txt, each against its pin (EXPECT_REFS_SHA256_<ARCH>, 64
# hex digits) and holding that arch's app ref alone (read_refs). DIR has an entry for every release arch and for nothing else, and
# the builds must have started from the same gh-pages commit (exit 3 otherwise: one of them saw another gh-pages). Sets $base, writes
# the refs of all arches to $tmp/ref.names and a refs.txt of the whole release (in the format of a single refs.txt, with the shared base) to
# $tmp/refs.merged. Only sha256sum and awk, besides the shell: --unpack runs it without ostree.
read_refs_dir() {
    rd_base=
    : > "$tmp/ref.all"
    : > "$tmp/refs.body"
    only_arch_dirs "$1"
    for rd_arch in $release_arches; do
        [ -f "$1/$rd_arch/refs.txt" ] || bad_input "$1/$rd_arch has no refs.txt"
        need_pin EXPECT_REFS_SHA256 "$rd_arch"
        check_sha256 "$1/$rd_arch/refs.txt" "$pin" "the refs.txt of the $rd_arch build"
        read_refs "$1/$rd_arch/refs.txt" "$rd_arch"
        if [ -z "$rd_base" ]; then
            rd_base=$base
        elif [ "$rd_base" != "$base" ]; then
            stale "the $rd_arch build started from $base, the others from $rd_base: they saw different gh-pages"
        fi
        cat "$tmp/ref.names" >> "$tmp/ref.all"
        awk -F'\t' '$1 != "base"' "$1/$rd_arch/refs.txt" >> "$tmp/refs.body"
    done
    base=$rd_base
    { printf 'base\t%s\n' "$base"; cat "$tmp/refs.body"; } > "$tmp/refs.merged"
    mv "$tmp/ref.all" "$tmp/ref.names"
}

# key_fpr FILE: the fingerprint of the key in a public key file (armored or not); nothing unless the file holds exactly one
# primary key and no secret key. Needs GNUPGHOME to be a scratch keyring.
key_fpr() {
    gpg --batch --quiet --show-keys --with-colons "$1" 2> /dev/null |
        awk -F: '$1 == "pub" { n++; w = 1; next } $1 == "sec" { bad = 1 } $1 == "fpr" && w { f = $10; w = 0 } END { if (n == 1 && !bad && f != "") print f }'
}

# read_signlist FILE [REFS]: checks sign-list.txt (one `ref TAB commit` per ref to sign: the app refs and, for a release, the appstream refs; a
# candidate signs its app ref alone, so the production key never signs more than the bundle needs) and
# writes the refs, one per line, to $tmp/sign.refs. With the refs.txt of the build: the app ref of the list is a ref of the
# build with the commit the build made, and every ref of the build is listed.
read_signlist() {
    : > "$tmp/sign.refs"
    signable=$app_refs_re
    [ "$branch" = beta ] || signable="$app_refs_re|$appstream_refs_re"
    while IFS=$tab read -r ref commit extra; do
        printf '%s\n' "$ref" | grep -Eq "^($signable)\$" || bad_input "sign list: bad ref '$ref'"
        printf '%s\n' "$commit" | grep -Eq '^[0-9a-f]{64}$' || bad_input "sign list: bad commit for $ref"
        [ -z "$extra" ] || bad_input "sign list: more than two fields for $ref"
        if [ -n "${2:-}" ]; then
            case $ref in
                app/*)
                    [ "$(awk -F'\t' -v r="$ref" '$1 == r { print $2 }' "$2")" = "$commit" ] \
                        || bad_input "sign list: $ref is not a ref of the build, or has another commit than the build made"
                    ;;
            esac
        fi
        printf '%s\n' "$ref" >> "$tmp/sign.refs"
    done < "$1"
    [ -s "$tmp/sign.refs" ] || bad_input "the sign list is empty"
    [ -z "$(sort "$tmp/sign.refs" | uniq -d)" ] || bad_input "the sign list has a ref twice"
    if [ -n "${2:-}" ]; then
        awk -F'\t' '$1 != "base" { print $1 }' "$2" > "$tmp/build.refs"
        while read -r ref; do
            grep -qxF "$ref" "$tmp/sign.refs" || bad_input "sign list: $ref of the build is not on it"
        done < "$tmp/build.refs"
    fi
}

# check_binding REPO REF COMMIT: the commit says it belongs to REF (ostree.ref-binding, which flatpak build-export and
# build-update-repo set on app, runtime and appstream commits alike: tried with flatpak 1.14.6), so a signed commit cannot be
# served under another ref.
check_binding() {
    [ "$(ostree --repo="$1" show --print-metadata-key=ostree.ref-binding "$3" 2> /dev/null)" = "['$2']" ] \
        || fail "$2 $3 is not bound to its own ref (ostree.ref-binding)"
}

# check_config FILE: the config of an ostree repository is read by every ostree and flatpak call, so it may hold only what
# `ostree init --mode=archive-z2` and flatpak build-update-repo write: no remote, no gpg setting, nothing else.
check_config() {
    [ -f "$1" ] || bad_input "the repository has no config file"
    if bad=$(grep -Evx '\[core\]|repo_version=1|mode=archive-z2|indexed-deltas=true|' "$1"); then
        printf '%s\n' "$bad" | sed 's/^/    /' >&2
        bad_input "the config of the repository has lines that are not the expected ones (see above)"
    fi
}

# ref_map REPO: "ref commit" for every ref of an ostree repository, sorted; stops if a ref cannot be read (an empty commit
# would pass the comparisons of check_pages_base). Refs under refs/mirrors are not listed by `ostree refs` but can end up in
# the summary, so a repository with anything but directories there (a ref, a symbolic link) is refused.
ref_map() {
    [ -z "$(find "$1/refs/mirrors" ! -type d 2> /dev/null)" ] || fail "$1 has a ref or a link under refs/mirrors"
    ostree --repo="$1" refs > "$tmp/ref_map.list" || fail "cannot list the refs of $1"
    LC_ALL=C sort "$tmp/ref_map.list" > "$tmp/ref_map.sorted"
    while read -r ref; do
        ref_commit=$(ostree --repo="$1" rev-parse "$ref") && [ -n "$ref_commit" ] || fail "cannot read the commit of $ref in $1"
        printf '%s %s\n' "$ref" "$ref_commit"
    done < "$tmp/ref_map.sorted"
}

# no_deltas REPO: static deltas carry the signature of their commit and are not part of a release (publish-repo.sh deletes
# them), so none may be in a repository that is about to be signed or has been.
no_deltas() {
    [ ! -e "$1/deltas" ] && [ ! -e "$1/delta-indexes" ] || fail "the repository has static deltas (deltas/ or delta-indexes/)"
}

# commit_time REPO COMMIT: the date of a commit, in seconds since 1970; fails if there is none.
commit_time() {
    ct=$(ostree --repo="$1" show "$2" 2> /dev/null | sed -n 's/^Date: *//p' | head -n1)
    [ -n "$ct" ] && date -u -d "$ct" +%s
}

# check_commit_dates REPO REF COMMIT [PUBLISHED]: a commit the key is about to sign is not dated more than commit_future_margin
# after now, and not before the commit it continues (PUBLISHED, read in the clone of gh-pages that check_pages_base made).
check_commit_dates() {
    cd_time=$(commit_time "$1" "$3") || fail "$2: cannot read the date of $3"
    [ "$cd_time" -le $(($(date +%s) + commit_future_margin)) ] || fail "$2: the new commit $3 is dated more than ${commit_future_margin}s after now"
    [ -z "${4:-}" ] || {
        cd_base=$(commit_time "$tmp/pages/repo" "$4") || fail "$2: cannot read the date of the published $4"
        [ "$cd_time" -ge "$cd_base" ] || fail "$2: the new commit $3 is older than the published head $4"
    }
}

# check_pages_base REPO: the repository (prepared or signed) against gh-pages as the build saw it, which the job that made
# the repository is not trusted for. Needs $remote, $base, $tmp and $tmp/sign.refs (read_signlist). Clones gh-pages at $base
# (anonymous, read-only) and requires: every ref that is not on the sign list is unchanged, with the same commit and detached
# metadata files as on gh-pages, and none was dropped; every listed ref continues its published commit (its parent is the
# published head) and is not older than it, or has no parent when it is new; no listed commit is dated beyond the margin of
# now (check_commit_dates); nothing else is new.
# Leaves "ref commit" of the published repository in $tmp/refs.pub. For a candidate (branch beta) gh-pages is not read at all: the
# published side is empty, so every ref must be new and on the sign list.
check_pages_base() {
    ref_map "$1" > "$tmp/refs.checked"
    mkdir "$tmp/pages"
    if [ "$branch" = beta ]; then
        # The repository of a candidate starts empty (read_refs refuses a base) and gh-pages, which exists, is not its base: every ref is new.
        : > "$tmp/refs.pub"
    elif [ "$base" = - ]; then
        heads=$(git ls-remote --heads "$remote" gh-pages | cut -f1)
        [ -z "$heads" ] || stale "the build saw no gh-pages, but it exists now ($heads)"
        : > "$tmp/refs.pub"
    else
        git clone --quiet --depth 1 --branch gh-pages "$remote" "$tmp/pages"
        [ "$(git -C "$tmp/pages" rev-parse HEAD)" = "$base" ] || stale "gh-pages is not at $base any more"
        mkdir -p "$tmp/pages/repo/refs/heads" "$tmp/pages/repo/refs/mirrors" "$tmp/pages/repo/refs/remotes" "$tmp/pages/repo/tmp"
        ref_map "$tmp/pages/repo" > "$tmp/refs.pub"
    fi
    while read -r ref commit; do
        now=$(awk -v r="$ref" '$1 == r { print $2 }' "$tmp/refs.checked")
        [ -n "$now" ] || fail "$ref of gh-pages is missing in the repository"
        if grep -qxF "$ref" "$tmp/sign.refs"; then
            [ "$(ostree --repo="$1" rev-parse "$now^" 2> /dev/null)" = "$commit" ] || fail "$ref: the new commit $now does not continue the published commit $commit"
            check_commit_dates "$1" "$ref" "$now" "$commit"
        else
            [ "$now" = "$commit" ] || fail "$ref is at $now in the repository and at $commit on gh-pages, and it is not on the sign list"
            # An unlisted head is signed already and stays so, but flatpak build-update-repo reads it with the key at hand.
            pb_obj=objects/$(printf '%s' "$commit" | cut -c1-2)/${commit#??}
            for pb_ext in commit commitmeta; do
                if [ -e "$tmp/pages/repo/$pb_obj.$pb_ext" ] || [ -e "$1/$pb_obj.$pb_ext" ]; then
                    cmp -s "$tmp/pages/repo/$pb_obj.$pb_ext" "$1/$pb_obj.$pb_ext" || fail "$ref: the head $commit differs from gh-pages in the repository (.$pb_ext)"
                fi
            done
        fi
    done < "$tmp/refs.pub"
    while read -r ref commit; do
        if awk -v r="$ref" '$1 == r { f = 1 } END { exit !f }' "$tmp/refs.pub"; then continue; fi
        grep -qxF "$ref" "$tmp/sign.refs" || fail "$ref is new in the repository and not on the sign list"
        if ostree --repo="$1" rev-parse "$commit^" > /dev/null 2>&1; then fail "$ref is new but its commit $commit has a parent"; fi
        check_commit_dates "$1" "$ref" "$commit"
    done < "$tmp/refs.checked"
}

# check_appstream_commit REPO REF COMMIT: the appstream commits (flatpak build-update-repo makes them in prepare, so
# they are not pinned by id like the build's) have the metadata keys, subject and empty body of an honest run (flatpak
# 1.14.6, tried): the two bindings (sorted, a duplicate counts) and an empty collection binding (''), "Update", no body.
# Their ref-binding is checked by check_binding. Other refs pass.
check_appstream_commit() {
    case $2 in appstream/* | appstream2/*) ;; *) return 0 ;; esac
    ostree --repo="$1" show --list-metadata-keys "$3" > "$tmp/as.keys" 2> /dev/null || fail "cannot read the metadata keys of $2 $3"
    [ "$(LC_ALL=C sort "$tmp/as.keys")" = "$(printf 'ostree.collection-binding\nostree.ref-binding')" ] || fail "$2 $3 has other metadata keys than ostree.collection-binding and ostree.ref-binding"
    [ "$(ostree --repo="$1" show --print-metadata-key=ostree.collection-binding "$3" 2> /dev/null)" = "''" ] || fail "$2 $3 is bound to a collection (ostree.collection-binding is not empty)"
    ostree --repo="$1" show "$3" > "$tmp/as.show" 2> /dev/null || fail "cannot read $2 $3"
    # What follows the header: the subject and the body, indented, each followed by an empty line, and for a signed commit
    # the lines of ostree about its signatures ("Found 1 signature:", not indented), which are not part of the message.
    sed -e '1,/^$/d' -e '/^Found [0-9][0-9]* signature/,$d' "$tmp/as.show" > "$tmp/as.msg"
    printf '    Update\n\n' | cmp -s - "$tmp/as.msg" || fail "$2 $3 has another subject or a body than 'Update' with none"
}

# check_repo_entries REPO: the top of an ostree repository holds only what ostree and flatpak write (tried: flatpak
# 1.14.6). ostree ignores any other file and the site would publish it as it is; deltas are refused by no_deltas.
check_repo_entries() {
    find "$1" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort > "$tmp/repo.entries"
    if bad=$(grep -Evx '\.lock|config|extensions|objects|refs|state|summaries|summary|summary\.idx|summary\.idx\.sig|summary\.sig|tmp' "$tmp/repo.entries"); then
        printf '%s\n' "$bad" | sed 's/^/    /' >&2
        fail "$1 has entries at its top that an ostree repository of this release does not have (see above)"
    fi
}

# check_repo_paths REPO: every file of an ostree repository is one that ostree writes: the config, .lock, an object
# (archive-z2 and the signatures of commits: commit, commitmeta, commitmeta2 which the real gh-pages has, dirmeta,
# dirtree, filez), the head of the app ref, of an appstream ref or of a legacy Locale or Debug ref that gh-pages still carries, the
# summary files and the summaries folder.
# Anything else (under state/, extensions/ or objects/, a stray file, a link) is ignored by ostree and the site would
# publish it as it is.
check_repo_paths() {
    (cd "$1" && find . ! -type d | LC_ALL=C sort) > "$tmp/repo.paths"
    if bad=$(grep -Evx '\./config|\./\.lock|\./objects/[0-9a-f]{2}/[0-9a-f]{62}\.(commit|commitmeta|commitmeta2|dirmeta|dirtree|filez)|\./refs/heads/('"$app_refs_re|$legacy_heads_re|$appstream_refs_re"')|\./summary|\./summary\.sig|\./summary\.idx|\./summary\.idx\.sig|\./summaries/[0-9a-f]{64}(\.gz|\.idx\.sig|-[0-9a-f]{64}\.delta)' "$tmp/repo.paths"); then
        printf '%s\n' "$bad" | head -n 20 | sed 's/^/    /' >&2
        fail "$1 has files that are not the files of an ostree repository (see above)"
    fi
}

# no_commitmeta REPO COMMIT: a commit about to be signed has no signature file (and none inside the repository's metadata).
# A .commitmeta2 is no signature: flatpak build-update-repo writes one (xa.reachable) for every head, unsigned ones too (tried,
# flatpak 1.14.6), so it is allowed.
no_commitmeta() {
    [ ! -e "$1/objects/$(printf '%s' "$2" | cut -c1-2)/${2#??}.commitmeta" ] || fail "commit $2 has a signature file already"
}

# heads_list REPO: the lines that prepare-flatpak-repo.sh pins for the signing job, one per ref and one per .commitmeta2:
# "ref TAB commit" for every file under refs/heads, then "path TAB sha256" for every .commitmeta2 (flatpak's xa.reachable,
# which flatpak build-update-repo reads when it signs the summary), each part sorted; find, cat, sha256sum and awk only.
# Needs $tmp. Returns 1 when anything cannot be read, or a ref file holds anything but one commit id.
heads_list() {
    (
        cd "$1/refs/heads" || exit 1
        find . -type f > "$tmp/hl.files" || exit 1
        sed 's|^\./||' "$tmp/hl.files" | LC_ALL=C sort > "$tmp/hl.refs"
        while read -r hl_ref; do
            hl_commit=$(cat "$hl_ref") || exit 1
            case $hl_commit in *[!0-9a-f]*) exit 1 ;; esac
            [ "${#hl_commit}" -eq 64 ] || exit 1
            printf '%s\t%s\n' "$hl_ref" "$hl_commit"
        done < "$tmp/hl.refs"
        cd "$1" || exit 1
        find objects -name '*.commitmeta2' > "$tmp/hl.meta" || exit 1
        LC_ALL=C sort "$tmp/hl.meta" > "$tmp/hl.sorted"
        xargs -r -d '\n' sha256sum < "$tmp/hl.sorted" > "$tmp/hl.sums" || exit 1
        awk '{ print $2 "\t" $1 }' "$tmp/hl.sums"
    )
}

# check_commit_names REPO: every commit object of the repository is named by its own SHA-256, which is how ostree names a
# commit (so a listed id is its content, and an unlisted head cannot have another xa.metadata than its id says). Needs $tmp.
check_commit_names() {
    find "$1/objects" -name '*.commit' -print0 > "$tmp/commit.files" || fail "cannot list the commit objects of $1"
    xargs -0 -r sha256sum < "$tmp/commit.files" > "$tmp/commit.sums" || fail "cannot hash the commit objects of $1"
    cn_bad=$(awk '{ n = split($2, p, "/"); id = p[n - 1] substr(p[n], 1, length(p[n]) - 7); if ($1 != id) print $2 }' "$tmp/commit.sums" | head -n 5)
    [ -z "$cn_bad" ] || { printf '%s\n' "$cn_bad" | sed 's/^/    /' >&2; fail "$1 has commit objects that do not hash to their names (see above)"; }
}

# no_large_objects REPO: no file over 100 MiB, which GitHub refuses in a push, so an object that big fails before the approval
# and not at the push after signing. Needs $tmp.
no_large_objects() {
    find "$1" -type f -size +100M > "$tmp/large.files" || fail "cannot look for large files in $1"
    if [ -s "$tmp/large.files" ]; then
        head -n 5 "$tmp/large.files" | sed 's/^/    /' >&2
        fail "$1 has a file over 100 MiB, which GitHub refuses to push (see above)"
    fi
}

# check_tree REPO HEADS_SHA256: what the archived repository must be, before anything with the key reads it: the config of
# an ostree repository, no static deltas, only the entries and files ostree writes, no summary (it is made again where the
# key is), every commit object named by its SHA-256, and the refs and .commitmeta2 files the ones prepare reported
# (heads_list hashed). Used by --check on the tree it archives and by --unpack on the archive it gets: find, grep, sha256sum
# and the shell only. Needs $tmp.
check_tree() {
    check_config "$1/config"
    no_deltas "$1"
    check_repo_entries "$1"
    check_repo_paths "$1"
    no_large_objects "$1"
    for ct_f in summary summary.sig summary.idx summary.idx.sig summaries; do
        [ ! -e "$1/$ct_f" ] || fail "the repository has $ct_f: the summary is made again where the key is"
    done
    check_commit_names "$1"
    heads_list "$1" > "$tmp/heads.list" || fail "cannot list the refs of $1"
    [ "$(sha256sum "$tmp/heads.list" | cut -d' ' -f1)" = "$2" ] \
        || fail "the refs and .commitmeta2 files of the repository are not the ones prepare-flatpak made (a ref was moved, added or dropped, or a file changed)"
}
