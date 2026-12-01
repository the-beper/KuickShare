# shellcheck shell=sh
# Sourced by check-version.sh and version-bump.sh, so that what the bump writes is what the release reads.
# Version order on MAJOR.MINOR.PATCH only: a prerelease tag such as v1.6.0-rc.1 sorts above v1.6.0 and does not count.
cargo_v() { sed -n 's/^version = "\(.*\)"/\1/p;/^\[dependencies\]/q' "$1" | head -1; }
cmake_v() { sed -n 's/^project(kuickshare VERSION \([0-9.]*\).*/\1/p' "$1"; }
meta_v() { sed -n 's/^ *<release version="\([^"]*\)".*/\1/p' "$1" | head -1; }
newest_of_release_tags() { grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1; }
newest_release_tag() { git -C "$1" tag -l 'v*' | newest_of_release_tags; }
