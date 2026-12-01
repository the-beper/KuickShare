#!/bin/sh
# Usage: build/build-env.sh [command...] (default: interactive shell)
# The build image is fedora45 (build/Containerfile).
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
image=localhost/kuickshare-build:fedora45

podman image exists "$image" || podman build -t "$image" -f "$root/build/Containerfile" "$root/build"

tty=; [ -t 0 ] && tty=-t

# The parallelism a caller sets (CARGO_BUILD_JOBS, CMAKE_BUILD_PARALLEL_LEVEL) reaches the build; unset, it stays unset.
exec podman run --rm -i $tty --userns=keep-id --network=host --security-opt label=disable \
    -e CARGO_BUILD_JOBS -e CMAKE_BUILD_PARALLEL_LEVEL \
    -e HOME="$HOME" -e PATH="$HOME/.cargo/bin:/usr/local/bin:/usr/bin" \
    -v "$HOME/.cargo:$HOME/.cargo" -v "$HOME/.rustup:$HOME/.rustup" \
    -v "$root:$root" -w "$root" \
    "$image" "${@:-bash}"
