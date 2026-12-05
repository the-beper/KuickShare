#!/bin/sh
# Builds an OSTree repository (dist/flatpak-repo, or $KUICKSHARE_FLATPAK_REPO) and dist/KuickShare-<arch>.flatpak, for the host's
# arch (x86_64 or aarch64), inside a throw-away rootless podman container. Runtimes and the Flatpak build cache live in the podman volume "kuickshare-flatpak", not on the host.
# Usage: build/flatpak/build-flatpak.sh [flatpak-builder options...]
# KUICKSHARE_FLATPAK_BRANCH (optional): stable (default) or beta, the Flatpak branch of the build (a release candidate is beta, see build/release/flatpak-lib.sh).
# Without --gpg-sign the exported commits are unsigned. The release does that on purpose: this build job has no key, and
# build/release/prepare-flatpak-repo.sh, sign-flatpak-repo.sh and finish-flatpak-repo.sh sign the commits in other jobs (see CONTRIBUTING.md, Releases).
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
# The branch of the build (stable, or beta for a release candidate; flatpak-lib.sh refuses any other value, empty included).
me=build-flatpak
# shellcheck source=build/release/flatpak-lib.sh
. "$root/build/release/flatpak-lib.sh"
image=localhost/kuickshare-flatpak:fedora45

if [ ! -e /run/.containerenv ]; then
    # Rootless podman only: root in the container is then the calling user on the host. No --privileged: bubblewrap, the
    # sandbox of flatpak-builder (and of its icon validation), needs /proc unmasked to mount its own (unmask=ALL) and
    # SYS_ADMIN and NET_ADMIN to create namespaces as container root. Without NET_ADMIN, "loopback: Failed RTM_NEWADDR".
    # The capabilities hold inside the container's user namespace only.
    [ "$(podman info --format '{{.Host.Security.Rootless}}')" = true ] || { echo "build-flatpak.sh needs rootless podman" >&2; exit 1; }
    podman image exists "$image" || podman build -t "$image" -f "$root/build/flatpak/Containerfile" "$root/build/flatpak"
    exec podman run --rm --security-opt unmask=ALL --cap-add SYS_ADMIN --cap-add NET_ADMIN --security-opt label=disable --network=host -e KUICKSHARE_FLATPAK_REPO -e KUICKSHARE_FLATPAK_BRANCH \
        -v kuickshare-flatpak:/var/lib/flatpak -v "$root:$root" -w "$root" \
        "$image" "$root/build/flatpak/build-flatpak.sh" "$@"
fi

cd "$root"
version=$(sed -n 's/^project(kuickshare VERSION \([0-9.]*\).*/\1/p' src/shell/CMakeLists.txt)
[ -n "$version" ] || { echo "version not found in src/shell/CMakeLists.txt" >&2; exit 1; }
id=io.github.the_beper.KuickShare
tools=dist/tmp/flatpak-builder-tools
# The build tree holds symlinks to /run, which on the host leads into the document portal and makes file scanners
# (VS Code, rust-analyzer) walk the whole home through it: keep it in the volume, not in the workspace.
builder=/var/lib/flatpak/builder
repo=$(readlink -m "${KUICKSHARE_FLATPAK_REPO:-dist/flatpak-repo}")
# A repository cloned from gh-pages lacks its empty directories (git keeps none).
if [ -d "$repo" ]; then mkdir -p "$repo/refs/heads" "$repo/refs/mirrors" "$repo/refs/remotes" "$repo/tmp"; fi

flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
# The build tools at fixed Flathub commits, one set per arch (Flathub builds each arch on its own, so the commits differ; pin
# the two exports of the same build): this is what the release builds with, so a change is a reviewed one. Re-check and bump:
# CONTRIBUTING.md, Pinned tools. The KDE runtime is the one the app runs on; the freedesktop runtime and the other extensions
# it pulls in are not pinned.
sdk=org.kde.Sdk//6.11
platform=org.kde.Platform//6.11
rust=org.freedesktop.Sdk.Extension.rust-stable//25.08
arch=$(flatpak --default-arch)
case $arch in
x86_64)
    sdk_commit=adaeaaee6a28c26b393d6484e1a6331c85a3fb1869804e3d6eb2db5a42fb976f
    platform_commit=2c059c881e5059ea801dc963cc970b83d775de03b98e9f570b31790e1f92ab5d
    rust_commit=09784a9989ae5a7fda6a2280033ca9aa32aac6907961da8b18be4590dd261507
    ;;
aarch64)
    sdk_commit=ec435d8a9ef8e968b8267fb3baaaf99f1fbc7aa158aff0dd1fa959f6cd748a89
    platform_commit=2466a2e0700664d03fbe6a105c7fc198bea32618787154f1f2262d23fa1c0284
    rust_commit=ff31047b5582073ea1284807c0d654c787a731d5ffda7dfba0922635dfad8d7b
    ;;
*) echo "build-flatpak.sh builds for x86_64 and aarch64, not $arch" >&2; exit 1 ;;
esac

from_flathub() {
    cmd=$1
    shift
    flatpak "$cmd" -y --noninteractive "$@" || {
        echo "flatpak $cmd failed: trying again without static deltas" >&2
        flatpak "$cmd" -y --noninteractive --no-static-deltas "$@"
    }
}
pin() {
    from_flathub update --commit="$2" "$1"
    pinned "$1" "$2"
}
pinned() { [ "$(flatpak info --show-commit "$1")" = "$2" ] || { echo "$1 is not at the pinned commit $2" >&2; exit 1; }; }
from_flathub install flathub "$sdk" "$platform" "$rust"
pin "$sdk" "$sdk_commit"
pin "$platform" "$platform_commit"
pin "$rust" "$rust_commit"
# Development, CI and the tarball build with rust-toolchain.toml's Rust: it must be this extension's rustc.
toolchain=$(sed -n 's/^channel = "\(.*\)"$/\1/p' rust-toolchain.toml)
rustc=$("$(flatpak info --show-location "$rust")/files/bin/rustc" --version)
rustc=$(printf '%s\n' "$rustc" | cut -d' ' -f2)
[ "$rustc" = "$toolchain" ] || { echo "$rust has rustc $rustc, rust-toolchain.toml says $toolchain: change both together (CONTRIBUTING.md, Pinned tools)" >&2; exit 1; }
mkdir -p dist/tmp
# Pinned: this code is third-party and runs in the release build job (which has no signing key, but builds what is published).
tools_rev=9d86d336a39b9af38b86f114b6ce5820fe260f91
[ -d "$tools" ] || git clone -q https://github.com/flatpak/flatpak-builder-tools "$tools"
git -C "$tools" checkout -q "$tools_rev"
python3 "$tools/cargo/flatpak-cargo-generator.py" Cargo.lock -o build/flatpak/cargo-sources.json
# Cargo deprecated the extensionless config file; the generator still writes it.
sed -i 's/"dest-filename": "config"/"dest-filename": "config.toml"/' build/flatpak/cargo-sources.json

cd build/flatpak
flatpak-builder --force-clean --disable-rofiles-fuse --default-branch="$branch" \
    --state-dir="$builder/state" --repo="$repo" "$@" \
    "$builder/build" "$id.yml"
cd "$root"
# No --install-deps-from: flatpak-builder would update every installed dependency to the Flathub head.
pinned "$sdk" "$sdk_commit"
pinned "$platform" "$platform_commit"
pinned "$rust" "$rust_commit"
flatpak build-bundle --arch="$arch" "$repo" "dist/KuickShare-$arch.flatpak" "$id" "$branch"
echo "Built dist/KuickShare-$arch.flatpak"
