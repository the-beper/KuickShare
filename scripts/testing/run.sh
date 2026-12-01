#!/usr/bin/env bash
# Quick hand test after a rebuild: starts the built daemon and shell with settings, history and received files in RAM (see sandbox.sh); everything is deleted when the shell closes.
# The sandbox starts with a synthetic transfer history (demo-history.py); NO_DEMO=1 starts it empty.
# Extra arguments go to the shell, for example: scripts/testing/run.sh --page settings
# It builds the daemon and the shell first (incremental, as CONTRIBUTING.md, Build); KUICKSHARE_NO_BUILD=1 runs what is built.
set -u

[ "$(id -u)" -ne 0 ] || { echo "run as your normal user, without sudo" >&2; exit 1; }
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
GUI=$ROOT/dist/tmp/cmake-dev/kuickshare
DAEMON=$ROOT/target/debug/kuickshared

if gdbus call --session -d org.freedesktop.DBus -o /org/freedesktop/DBus \
    -m org.freedesktop.DBus.NameHasOwner io.github.the_beper.KuickShare | grep -q true; then
    echo "another KuickShare is running on this session: quit it first" >&2
    exit 1
fi

if [ -z "${KUICKSHARE_NO_BUILD:-}" ]; then
    "$ROOT/build/build-env.sh" cargo build || exit 1
    "$ROOT/build/build-env.sh" sh -c 'cmake -S src/shell -B dist/tmp/cmake-dev -G Ninja >/dev/null && cmake --build dist/tmp/cmake-dev' || exit 1
fi
[ -x "$GUI" ] && [ -x "$DAEMON" ] || { echo "binaries missing: build them (CONTRIBUTING.md, Build) or drop KUICKSHARE_NO_BUILD" >&2; exit 1; }

# shellcheck source=scripts/testing/sandbox.sh
. "$(dirname "$0")/sandbox.sh"
if [ -z "${NO_DEMO:-}" ]; then
    mkdir -p "$SANDBOX/home/.local/share/kuickshare"
    "$(dirname "$0")/demo-history.py" "$SANDBOX/home/.local/share/kuickshare/history.json"
fi
DAEMON_PID=
cleanup() {
    if [ -n "$DAEMON_PID" ]; then
        kill "$DAEMON_PID" 2>/dev/null
        sleep 1
        kill -9 "$DAEMON_PID" 2>/dev/null
    fi
    sandbox_cleanup
}
trap cleanup EXIT
trap 'exit 0' INT TERM HUP

RUST_LOG=${RUST_LOG:-info} env "${SANDBOX_ENV[@]}" "$DAEMON" &
DAEMON_PID=$!
sleep 2
env "${SANDBOX_ENV[@]}" "$GUI" "$@"
