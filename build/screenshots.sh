#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
image=localhost/kuickshare-shots:fedora45

usage() {
    cat <<'USAGE'
Usage: build/screenshots.sh

Renders the screenshots of the documentation in a rootless podman container, in a nested KWin on a virtual output (build/screenshots/shoot.sh runs scripts/screenshots/all.sh in it), so nothing opens on the desktop of the host and the colours are Breeze whatever the desktop uses. It builds the shell in dist/tmp/cmake-dev (as CONTRIBUTING.md describes) and the image of build/screenshots/Containerfile first.

It writes send, send-files, transfers and preferences as PNGs to docs/screenshots (Breeze Light) and docs/screenshots/dark (Breeze Dark). pair.png is taken by hand, see CONTRIBUTING.md.

KWin composites with OpenGL, so the run needs the GPU of the host (/dev/dri).
USAGE
}
case ${1:-} in
-h | --help) usage; exit 0 ;;
'') ;;
*) usage >&2; exit 2 ;;
esac

[ -e /dev/dri ] || { echo "build/screenshots.sh needs the host GPU (/dev/dri) for KWin's compositing" >&2; exit 1; }
build="$root/build/build-env.sh"
"$build" true
# Built on every run: the layer cache makes an unchanged Containerfile cheap, and a changed one or a new build image is never missed
podman build -t "$image" -f "$root/build/screenshots/Containerfile" "$root/build/screenshots"
jobs=$(($(nproc) / 2))
[ "$jobs" -ge 1 ] || jobs=1
"$build" env CMAKE_BUILD_PARALLEL_LEVEL="$jobs" sh -c 'cmake -S src/shell -B dist/tmp/cmake-dev -G Ninja >/dev/null && cmake --build dist/tmp/cmake-dev'
# podman directly rather than build-env.sh: the run takes the host's GPU, which KWin's OpenGL compositing needs (without it KWin crashes at the first screenshot). No display, bus or session variable of the host goes in
in_shots_image() {
    podman run --rm --userns=keep-id --group-add keep-groups --device /dev/dri --security-opt label=disable \
        -v "$root:$root" -w "$root" "$image" "$@"
}
in_shots_image sh build/screenshots/shoot.sh "$root/docs/screenshots" light
in_shots_image sh build/screenshots/shoot.sh "$root/docs/screenshots/dark" dark
ls -l "$root/docs/screenshots" "$root/docs/screenshots/dark"
