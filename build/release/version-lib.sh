# shellcheck shell=sh
# Sourced by check-version.sh and version-bump.sh, so that what the bump writes is what the release reads, and by verify-assets.sh, publish.sh and post-publish.sh for release_files.
# A tag is vX.Y.Z (a release, Flatpak branch stable) or vX.Y.Z-rc.N (a release candidate, N from 1 without a leading zero, branch
# beta). Order: a candidate is below its release and above every earlier release, and candidates of one version go by N. Only the
# X.Y.Z part is ever given to sort -V (it sorts 2.0.0 before 2.0.0-rc.1: coreutils 9.11), and only for stable tags and cores.
# Only for the scripts in this folder: the folder comes from $0 when this file is sourced, because they change directory later.
release_lib_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
# release_files: the files of a release that the build jobs make, one per line, in the order of SHA256SUMS (SHA256SUMS itself is not in
# the list): the AppImage, its .zsync, the tarball, then the Flatpak bundle of every release arch (release_arches of flatpak-lib.sh,
# read in a subshell: flatpak-lib.sh defines fail and bad_input for its own scripts). A failure prints nothing and returns 1: a caller
# takes the list into a variable first, since $(...) inside a command loses the status.
release_files() {
    rf_bundles=$(
        # shellcheck source=build/release/flatpak-lib.sh
        . "$release_lib_dir/flatpak-lib.sh"
        for a in $release_arches; do printf 'KuickShare-%s.flatpak\n' "$a"; done
    ) || return 1
    [ -n "$rf_bundles" ] || return 1
    printf '%s\n' KuickShare-x86_64.AppImage KuickShare-x86_64.AppImage.zsync KuickShare-x86_64.tar.gz "$rf_bundles"
}
cargo_v() { sed -n 's/^version = "\(.*\)"/\1/p;/^\[dependencies\]/q' "$1" | head -1; }
cmake_v() { sed -n 's/^project(kuickshare VERSION \([0-9.]*\).*/\1/p' "$1"; }
meta_v() { sed -n 's/^ *<release version="\([^"]*\)".*/\1/p' "$1" | head -1; }
tag_ok() { printf '%s\n' "$1" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-rc\.[1-9][0-9]*)?$'; }
# core_of VERSION-OR-TAG: X.Y.Z of vX.Y.Z[-rc.N] or X.Y.Z[-rc.N]
core_of() { printf '%s\n' "$1" | sed -e 's/^v//' -e 's/-rc\..*$//'; }
branch_of() { case $1 in *-rc.*) echo beta ;; *) echo stable ;; esac; }
# core_above A B: A is above B, both X.Y.Z
core_above() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | tail -1)" = "$1" ]; }
newest_of_release_tags() { grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1; }
newest_release_tag() { git -C "$1" tag -l 'v*' | newest_of_release_tags; }
# newest_candidate_of CORE: the candidate tag of X.Y.Z with the highest N among the tags on stdin; nothing if there is none
newest_candidate_of() {
    awk -v p="v$1-rc." 'index($0, p) == 1 { n = substr($0, length(p) + 1); if (n ~ /^[1-9][0-9]*$/ && n + 0 > m) { m = n + 0; t = $0 } } END { if (t != "") print t }'
}
# metainfo_problem FILE VERSION: prints what is wrong with the <release> history of the metainfo for a first entry VERSION
# (X.Y.Z or X.Y.Z-rc.N), and nothing when it is right. Every version is X.Y.Z or X.Y.Z-rc.N, and type="development" is on the
# candidates and on nothing else. Under a release no entry is a candidate. Under a candidate come only candidates of its X.Y.Z
# with a lower N, then the earlier releases.
metainfo_problem() {
    awk -v want="$2" '
        function fail(m) { print m; bad = 1; exit }
        /^ *<release / {
            v = $0; sub(/.*version="/, "", v); sub(/".*/, "", v)
            dev = ($0 ~ /type="development"/)
            if (v !~ /^[0-9]+\.[0-9]+\.[0-9]+(-rc\.[1-9][0-9]*)?$/) fail("the metainfo has an entry with the version \"" v "\", not X.Y.Z or X.Y.Z-rc.N")
            cand = (v ~ /-rc\./)
            if (cand && !dev) fail("the metainfo entry " v " is a candidate without type=\"development\"")
            if (!cand && dev) fail("the metainfo entry " v " has type=\"development\" and is not a candidate")
            core = v; sub(/-rc\..*/, "", core)
            num = v; sub(/.*-rc\./, "", num)
            wcand = (want ~ /-rc\./)
            wcore = want; sub(/-rc\..*/, "", wcore)
            if (++n == 1) { if (v != want) fail("the first <release> of the metainfo is " v ", not " want); last = num + 0; open = cand; next }
            if (!wcand) { if (cand) fail("the metainfo has the candidate " v " under the release " want ": a release replaces its candidates (version-bump.sh drops them)"); next }
            if (cand) {
                if (!open) fail("the metainfo has the candidate " v " under an earlier release")
                if (core != wcore) fail("the metainfo has the candidate " v " under " want ", a candidate of another version")
                if (num + 0 >= last) fail("the metainfo has the candidate " v " under " want ", not below it")
                last = num + 0
            } else open = 0
        }
        END { if (n == 0 && !bad) print "the metainfo has no <release>" }' "$1"
}
