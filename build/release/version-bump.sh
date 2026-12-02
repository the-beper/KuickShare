#!/bin/sh
# Sets the version of the sources for a release or a release candidate, in the three places check-version.sh compares with the
# tag (CONTRIBUTING.md, Making a release): the [package] version of Cargo.toml (and kuickshare-core in Cargo.lock),
# project(kuickshare VERSION) of src/shell/CMakeLists.txt, and a new first <release> of the metainfo dated today (UTC),
# whose notes come from NOTES and which links the GitHub release page of the tag in a <url type="details">. The screenshot URLs of the
# metainfo move to the tag too (Flathub wants a tag or a commit, never a branch). Never commits, tags or pushes.
#   build/release/version-bump.sh X.Y.Z[-rc.N] NOTES
# The version is X.Y.Z (a release) or X.Y.Z-rc.N (a release candidate, N from 1), numbers without leading zeros. Cargo and CMake
# take X.Y.Z for both, because CMake takes no suffix and the shell replaces a core whose version differs from its own. What a bump
# does depends on where the sources stand (the first <release> of the metainfo):
#   X.Y.Z-rc.N, sources at a release below X.Y.Z   first candidate: the three files move to X.Y.Z, the entry is type="development"
#   X.Y.Z-rc.N, sources at X.Y.Z-rc.M with M < N   next candidate: Cargo and CMake stay, a new development entry goes on top
#   X.Y.Z, sources at a release below X.Y.Z        a release: the three files move to X.Y.Z, no type
#   X.Y.Z, sources at a candidate of X.Y.Z         the promotion: Cargo and CMake stay, the candidate entries are dropped
# Refused: a candidate of a version that is released or not above the sources, a candidate that does not follow the one on top,
# a release other than the version of the candidate on top. The tags of this clone are checked: a release must be above every release
# tag, a candidate above every release tag by X.Y.Z and above the candidate tags of its X.Y.Z by N.
#       NOTES  a text file: the first line is the summary (the <p> for software centers), every other line is
#              "- text", one item each (the "What's Changed" list of the GitHub release); empty lines are skipped.
#   KUICKSHARE_ROOT  (optional) the checkout, default the one this script is in
# The notes are plain text (no markup). The tag checks see only the tags of this clone: run git fetch --tags first.
# Exit codes: 0 done; 1 a check failed (not above the current version, the newest release tag or the newest candidate tag, the tag
# exists, uncommitted changes in a file to change, sources at different versions, a metainfo history that check-version.sh would refuse);
# 2 bad input (usage, version, notes).
# Nothing is written unless every check passed.
set -eu
root=${KUICKSHARE_ROOT:-$(cd "$(dirname "$0")/../.." && pwd)}
prog=version-bump
# shellcheck source=build/release/version-lib.sh
. "$(dirname "$0")/version-lib.sh"
fail() { echo "$prog: $*" >&2; exit 1; }
bad() { echo "$prog: $*" >&2; exit 2; }

[ $# -eq 2 ] || bad "usage: build/release/version-bump.sh X.Y.Z[-rc.N] NOTES"
new=$1
notes=$2
[ -f "$notes" ] || bad "the notes file $notes does not exist"
notes=$(cd "$(dirname "$notes")" && pwd)/$(basename "$notes")
case $new in *[!0-9.rc-]* | '') bad "$new is not X.Y.Z or X.Y.Z-rc.N (numbers without leading zeros)" ;; esac
printf '%s\n' "$new" | grep -Eqx '(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-rc\.[1-9][0-9]*)?' || bad "$new is not X.Y.Z or X.Y.Z-rc.N (numbers without leading zeros)"
core=$(core_of "$new")
candidate=0
case $new in *-rc.*) candidate=1 ;; esac
cd "$root"
git rev-parse --git-dir > /dev/null 2>&1 || bad "$root is not a git checkout"
meta=data/io.github.the_beper.KuickShare.metainfo.xml
cml=src/shell/CMakeLists.txt
for f in Cargo.toml Cargo.lock "$cml" "$meta"; do [ -f "$f" ] || fail "$f is missing"; done

lock_v() { awk '$0 == "name = \"kuickshare-core\"" { getline; sub(/^version = "/, ""); sub(/"$/, ""); print; exit }' "$1"; }

cur=$(cargo_v Cargo.toml)
[ -n "$cur" ] || fail "Cargo.toml has no version"
for pair in "$cml:$(cmake_v "$cml")" "kuickshare-core in Cargo.lock:$(lock_v Cargo.lock)"; do
    [ "${pair##*:}" = "$cur" ] || fail "${pair%:*} says '${pair##*:}', Cargo.toml says '$cur'"
done
top=$(meta_v "$meta")
{ tag_ok "v$top" && [ "$(core_of "$top")" = "$cur" ]; } || fail "the first metainfo <release> says '$top', Cargo.toml says '$cur'"
top_candidate=0
case $top in *-rc.*) top_candidate=1 ;; esac
promote=0
if [ "$candidate" = 1 ] && [ "$top_candidate" = 1 ]; then
    [ "$core" = "$cur" ] || fail "the sources are at the candidate $top: the next candidate is $cur-rc.N, and $new is of another version"
    [ "${new##*-rc.}" -gt "${top##*-rc.}" ] || fail "$new is not above the candidate $top the sources are at"
elif [ "$candidate" = 1 ]; then
    core_above "$core" "$cur" || fail "$new is not above the current version $cur (a candidate is of a version above the sources)"
elif [ "$top_candidate" = 1 ]; then
    [ "$new" = "$cur" ] || fail "the sources are at the candidate $top: release $cur to promote it, or cut another candidate ($cur-rc.N); $new is of another version"
    promote=1
else
    core_above "$new" "$cur" || fail "$new is not above the current version $cur"
fi
if git rev-parse --verify --quiet "refs/tags/v$new" > /dev/null; then fail "the tag v$new exists already"; fi
newest=$(newest_release_tag .)
[ -z "$newest" ] || core_above "$core" "${newest#v}" || fail "$new is not above the newest release tag $newest (check-version.sh refuses it)"
if [ "$candidate" = 1 ]; then
    newest_cand=$(git tag -l 'v*' | newest_candidate_of "$core")
    [ -z "$newest_cand" ] || [ "${newest_cand##*-rc.}" -lt "${new##*-rc.}" ] || fail "$new is not above the candidate tag $newest_cand (check-version.sh refuses it)"
fi
[ -z "$(git status --porcelain -- Cargo.toml Cargo.lock "$cml" "$meta")" ] || fail "Cargo.toml, Cargo.lock, $cml or the metainfo has uncommitted changes: commit or drop them first"

date=$(date -u +%F)
t=$(mktemp -d "${TMPDIR:-/tmp}/version-bump.XXXXXX")
trap 'rm -rf "$t"' EXIT

awk 'function esc(s) { gsub(/&/, "\\&amp;", s); gsub(/</, "\\&lt;", s); gsub(/>/, "\\&gt;", s); return s }
    { sub(/\r$/, ""); gsub(/\t/, " "); sub(/ +$/, "") }
    /[[:cntrl:]]/ { print "line " NR " has a control character" > "/dev/stderr"; err = 1; exit 1 }
    /^ *$/ { next }
    !p { if ($0 ~ /^- /) { print "the first line must be the summary, not an item" > "/dev/stderr"; err = 1; exit 1 }
         s = $0; sub(/^ +/, "", s); p = 1; print "        <p>" esc(s) "</p>"; print "        <ul>"; next }
    /^- / { s = substr($0, 3); sub(/^ +/, "", s); print "          <li>" esc(s) "</li>"; n++; next }
    { print "line " NR " is not an item (\"- text\"): " $0 > "/dev/stderr"; err = 1; exit 1 }
    END { if (err) exit 1; if (!p || !n) { print "the notes need a summary and at least one item" > "/dev/stderr"; exit 1 } print "        </ul>" }' \
    "$notes" > "$t/desc" || bad "bad notes in $notes"

# Cargo and CMake say the core: for the next candidate and the promotion it is the version they have, and the copy is the same file.
awk -v cur="$cur" -v new="$core" '!done && $0 == "version = \"" cur "\"" { $0 = "version = \"" new "\""; done = 1 } { print }' Cargo.toml > "$t/toml"
awk -v cur="$cur" -v new="$core" '$0 == "name = \"kuickshare-core\"" { n = 1 } n && $0 == "version = \"" cur "\"" { $0 = "version = \"" new "\""; n = 0 } { print }' Cargo.lock > "$t/lock"
awk -v cur="$cur" -v new="$core" 'BEGIN { p = "project(kuickshare VERSION " }
    !done && index($0, p cur) == 1 { rest = substr($0, length(p cur) + 1); if (rest == "" || rest ~ /^[ )]/) { $0 = p new rest; done = 1 } } { print }' "$cml" > "$t/cml"
# A promotion drops the development entries on top, which the new entry replaces.
awk -v new="$new" -v date="$date" -v desc="$t/desc" -v dev="$candidate" -v drop="$promote" '
    skip { if ($0 ~ /<\/release>/) skip = 0; next }
    /^  <releases>/ && !done { print; print "    <release version=\"" new "\" date=\"" date "\"" (dev == 1 ? " type=\"development\"" : "") ">"; print "      <description>"
        while ((getline l < desc) > 0) print l; print "      </description>"
        print "      <url type=\"details\">https://github.com/the-beper/KuickShare/releases/tag/v" new "</url>"; print "    </release>"; done = 1; top = 1; next }
    top && drop == 1 && /^ *<release / && /type="development"/ { if ($0 !~ /\/> *$/) skip = 1; next }
    /^ *<release / { top = 0 }
    /<image/ { sub(/raw\.githubusercontent\.com\/the-beper\/KuickShare\/[^\/]+\/docs\/screenshots\//, "raw.githubusercontent.com/the-beper/KuickShare/v" new "/docs/screenshots/") }
    { print }' "$meta" > "$t/meta"
grep -q "<release version=\"$new\"" "$t/meta" || fail "no <releases> block found in $meta"
shots=https://raw.githubusercontent.com/the-beper/KuickShare/v$new/docs/screenshots/
for url in $(sed -n 's/.*<image[^>]*>\(.*\)<\/image>.*/\1/p' "$t/meta"); do
    case $url in "$shots"*) ;; *) fail "the screenshot $url of $meta is not under raw.githubusercontent.com/the-beper/KuickShare/<ref>/docs/screenshots/, so it cannot move to the tag v$new" ;; esac
    [ -f "docs/screenshots/${url#"$shots"}" ] || fail "the screenshot $url of $meta is not a file of docs/screenshots/, so it would not exist at the tag v$new"
done
grep '<image' "$t/meta" | grep -vq '<image[^>]*>[^<]*</image>' && fail "an <image> of $meta does not fit on one line, so its URL cannot move to the tag v$new"

# Read the new files back as check-version.sh does, before any is written.
for pair in "Cargo.toml:$(cargo_v "$t/toml")" "$cml:$(cmake_v "$t/cml")" "kuickshare-core in Cargo.lock:$(lock_v "$t/lock")"; do
    [ "${pair##*:}" = "$core" ] || fail "could not set the version in ${pair%:*} (it would say '${pair##*:}')"
done
[ "$(meta_v "$t/meta")" = "$new" ] || fail "could not set the version in the first metainfo <release> (it would say '$(meta_v "$t/meta")')"
problem=$(metainfo_problem "$t/meta" "$new")
[ -z "$problem" ] || fail "the new metainfo would not pass check-version.sh: $problem"

cp "$t/toml" Cargo.toml && cp "$t/lock" Cargo.lock && cp "$t/cml" "$cml" && cp "$t/meta" "$meta" || fail "could not write the files; undo with: git checkout -- Cargo.toml Cargo.lock $cml $meta"

if [ "$core" = "$cur" ]; then
    echo "$prog: $top -> $new in $meta ($date; Cargo.toml, Cargo.lock and $cml stay at $cur)"
else
    echo "$prog: $cur -> $new in Cargo.toml, Cargo.lock, $cml and $meta ($date)"
fi
echo "next: review git diff, commit (\"Release $new\") on a branch, merge it through a pull request, then tag the merge commit v$new (CONTRIBUTING.md, Making a release)"
