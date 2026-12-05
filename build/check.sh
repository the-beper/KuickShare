#!/bin/sh
# Every automated check, the same list locally and in CI. It needs the build image (Qt, KF6, ECM,
# dbus-daemon, gettext): locally run it as `build/build-env.sh build/check.sh [all|gates|build]`.
# `gates` needs no build and no Rust (CI runs it beside `build`); with no argument both run, the gates first, and it fails if either does.
set -eu
cd "$(dirname "$0")/.."
export QT_QPA_PLATFORM="${QT_QPA_PLATFORM:-offscreen}"

phase=${1:-all}
case $phase in
all | gates | build) ;;
*) echo "usage: build/check.sh [all|gates|build]" >&2; exit 2 ;;
esac
if [ "$phase" = all ]; then
    # Both phases run, so a pending translation does not hide the result of the build; the run fails if either does.
    status=0
    sh build/check.sh gates || status=1
    sh build/check.sh build || status=1
    exit "$status"
fi

step() { printf '\n== %s\n' "$*"; }

# A hung test would otherwise run until the job's timeout and the log would not name it. `timeout` stops the test binaries and the dbus-daemon they started too, and reports a run that overran as exit 124 (137 if it needed the KILL sent after 10 s). Measured on a development machine: each cargo run takes 5 to 11 s and the slowest ctest test 3.3 s (the CoreBridge contract test, up to about 5 s under load; the others 0.7 s or less), so the limits are 300 s and 60 s (at least 5 times and 10 times what was measured).
cargo_test_limit=300
ctest_limit=60
limited() {
    label=$1
    shift
    status=0
    timeout -k 10 "$cargo_test_limit" "$@" || status=$?
    if [ "$status" = 124 ] || [ "$status" = 137 ]; then
        echo "$label timed out after ${cargo_test_limit} s or was killed" >&2
    fi
    return "$status"
}

if [ "$phase" != build ]; then
    step "C++ format"
    find src/shell tests/shell \( -name '*.cpp' -o -name '*.h' \) -exec clang-format --dry-run -Werror {} +

    step "cppcheck"
    # The ids switched off here are explained in CONTRIBUTING.md (Code style); tests/ci checks that the two lists match.
    cppcheck --language=c++ --library=qt --enable=style --inline-suppr --error-exitcode=1 -q \
        --suppress=returnByReference --suppress=useStlAlgorithm --suppress=shadowFunction \
        '--suppress=redundantAssignment:tests/*' src/shell tests/shell

    step "REUSE"
    reuse lint

    step "Metainfo and desktop file"
    xmllint --noout data/*.metainfo.xml
    # --pedantic never makes the command fail, so its notes are filtered here: the only one accepted is the
    # capital letters of the app id, which the id of the published app cannot change.
    report=$(appstreamcli validate --pedantic --no-net data/*.metainfo.xml) || { printf '%s\n' "$report" >&2; exit 1; }
    printf '%s\n' "$report"
    notes=$(printf '%s\n' "$report" | awk '/^P:/ && !/ cid-contains-uppercase-letter io\.github\.the_beper\.KuickShare$/')
    [ -z "$notes" ] || { echo "pedantic notes of appstreamcli:" >&2; printf '%s\n' "$notes" >&2; exit 1; }
    desktop-file-validate data/io.github.the_beper.KuickShare.desktop
    # The Dolphin service menu is a KDE `Type=Service`, which desktop-file-validate rejects: check what KDE needs instead.
    # Every name in Actions= has a [Desktop Action] group with Name and Exec, and every such group is listed.
    awk -F= '
        /^\[/ { group = ($0 ~ /^\[Desktop Action /) ? substr($0, 17, length($0) - 17) : ($0 == "[Desktop Entry]" ? "-" : "?"); if (group !~ /^[-?]$/) have[group] = 1; next }
        group == "-" && $1 == "Type" { type = $2 }
        group == "-" && $1 == "Actions" { listed = $2 }
        group !~ /^[-?]$/ && $1 == "Name" { name[group] = 1 }
        group !~ /^[-?]$/ && $1 == "Exec" { exec_[group] = 1 }
        END {
            bad = (type != "Service") || (listed == "")
            n = split(listed, acts, ";")
            for (i = 1; i <= n; i++) if (acts[i] != "" && !(acts[i] in have)) bad = 1
            for (g in have) if (!(g in name) || !(g in exec_) || index(";" listed ";", ";" g ";") == 0) bad = 1
            exit bad
        }' data/kuickshare-send.desktop || { echo "data/kuickshare-send.desktop is not a valid service menu" >&2; exit 1; }

    step "Catalogs"
    # The sources against po/POTFILES.in and the catalogs, and no language with a pending or fuzzy entry (CONTRIBUTING.md, Translations).
    po/extract.sh --check
    python3 scripts/po.py status --strict
    while read -r l; do msgfmt -c --statistics -o /dev/null "po/$l.po"; done < po/LINGUAS

    step "Flatpak pins"
    # The refs pinned in build-flatpak.sh are the runtime of the manifest, and every pin is a full commit id.
    manifest=build/flatpak/io.github.the_beper.KuickShare.yml
    runtime=$(sed -n 's/^runtime-version: "\(.*\)"$/\1/p' "$manifest")
    grep -qx "sdk=org.kde.Sdk//$runtime" build/flatpak/build-flatpak.sh
    grep -qx "platform=org.kde.Platform//$runtime" build/flatpak/build-flatpak.sh
    # One set of pins per arch (x86_64 and aarch64): each name twice.
    for pin in sdk platform rust; do
        [ "$(grep -Ec "^ *${pin}_commit=[0-9a-f]{64}\$" build/flatpak/build-flatpak.sh)" = 2 ] || { echo "build-flatpak.sh does not pin ${pin}_commit once per arch to a full commit id" >&2; exit 1; }
    done
    # Workflows install rustup with no default toolchain, so the Rust is the one of rust-toolchain.toml; rustup would
    # prefer a legacy rust-toolchain file to it.
    [ ! -e rust-toolchain ] || { echo "rust-toolchain.toml is the toolchain file: remove the legacy rust-toolchain" >&2; exit 1; }
    if grep -n -- '--default-toolchain' .github/workflows/*.yml | grep -v -- '--default-toolchain none$'; then echo "a workflow installs a Rust toolchain of its own, not rust-toolchain.toml's" >&2; exit 1; fi
    # The release builds in images named by digest, never by the tag they carry today (see CONTRIBUTING.md, Pinned tools).
    for img in kuickshare-build kuickshare-flatpak kuickshare-appimage; do
        grep -Eq "ghcr\.io/the-beper/$img:[a-z0-9]+@sha256:[0-9a-f]{64}" .github/workflows/release.yml || { echo "release.yml does not pin $img by digest" >&2; exit 1; }
    done
    if grep -o 'ghcr\.io/the-beper/[^ "]*' .github/workflows/release.yml | grep -Ev '@sha256:[0-9a-f]{64}$'; then echo "release.yml has an image without a digest" >&2; exit 1; fi
fi

if [ "$phase" != gates ]; then
    step "rustfmt"
    cargo fmt --check
    (cd third_party/rqs_lib && cargo fmt --check)

    step "Clippy"
    cargo clippy --locked --all-targets --all-features -- -D warnings

    step "Rust tests"
    # Built first, so the limit below counts the run and not the compilation.
    # Also builds target/debug/kuickshared (dbus_api needs it), which corebridge_daemon_test runs.
    cargo test --locked --all-features --no-run
    cargo test -p rqs_lib --no-run
    limited "The Rust tests of the workspace" cargo test --locked --all-features
    # The vendored library is not a workspace member; its Cargo.lock is tracked.
    limited "The tests of third_party/rqs_lib" cargo test -p rqs_lib

    step "Crate licenses"
    # The notices of the linked crates follow Cargo.lock; the script reads the crate sources, which the fetch provides.
    cargo fetch --locked
    python3 build/crate_licenses.py --check

    step "Shell build and tests"
    cmake -S src/shell -B dist/tmp/cmake-dev -G Ninja -DBUILD_TESTING=ON
    cmake --build dist/tmp/cmake-dev
    ctest --test-dir dist/tmp/cmake-dev --output-on-failure --timeout "$ctest_limit"

    step "qmllint"
    # qmllint only sees the files the QML module lists: a new file that is not registered would be skipped silently.
    # The pattern is anchored so the `../../src/shell/qml/` lines of the test module do not count.
    for qml in src/shell/qml/*.qml; do
        grep -Eq "^[[:space:]]*qml/$(basename "$qml")[[:space:]]*\$" src/shell/CMakeLists.txt || { echo "$qml is not registered in src/shell/CMakeLists.txt" >&2; exit 1; }
    done
    cmake --build dist/tmp/cmake-dev --target kuickshare_qmllint
fi
