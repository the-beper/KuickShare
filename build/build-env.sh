#!/bin/sh
# Usage: build/build-env.sh [command...] (default: interactive shell)
# The build image is fedora45 (build/Containerfile).
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
image=localhost/kuickshare-build:fedora45

podman image exists "$image" || podman build -t "$image" -f "$root/build/Containerfile" "$root/build"

tty=; [ -t 0 ] && tty=-t

# Rust lives in the Podman volumes kuickshare-rustup and kuickshare-cargo, not on the host: rustup is set up there on the
# first run, and rustup installs the toolchain of rust-toolchain.toml on the first cargo call that lacks it (`podman
# volume rm` the two to start over).
rust_setup='[ -x /opt/cargo/bin/rustup ] || {
    command -v rustup-init >/dev/null || { echo "the build image has no rustup-init: rebuild it with podman build -t '"$image"' -f build/Containerfile build" >&2; exit 1; }
    rustup-init -y -q --no-modify-path --profile minimal --default-toolchain none || exit 1
}
exec "$@"'

# The parallelism a caller sets (CARGO_BUILD_JOBS, CMAKE_BUILD_PARALLEL_LEVEL) reaches the build; unset, it stays unset.
exec podman run --rm -i $tty --userns=keep-id --network=host --security-opt label=disable \
    -e CARGO_BUILD_JOBS -e CMAKE_BUILD_PARALLEL_LEVEL \
    -e HOME="$HOME" -e RUSTUP_HOME=/opt/rustup -e CARGO_HOME=/opt/cargo -e PATH=/opt/cargo/bin:/usr/local/bin:/usr/bin \
    -v kuickshare-rustup:/opt/rustup -v kuickshare-cargo:/opt/cargo \
    -v "$root:$root" -w "$root" \
    "$image" sh -c "$rust_setup" sh "${@:-bash}"
