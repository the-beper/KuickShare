#!/bin/sh
# Captures the window of the demo (see demo.sh) as <name>.png, at the size the app opens with.
# Needs spectacle, dbus-daemon, gdbus and python3 with PyGObject, on the host's Plasma session or in the nested KWin of build/screenshots.sh.
# Usage: scripts/screenshots/shoot.sh <name> [kuickshare options and files...]
# Output goes to docs/screenshots unless OUT says otherwise; KUICKSHARE_THEME=dark is passed on to demo.sh.
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
out=${OUT:-$root/docs/screenshots}
name=$1
shift
mkdir -p "$out"
log=${TMPDIR:-/tmp}/kuickshare-demo.log
"$here/demo.sh" "$@" > "$log" 2>&1 &
demo=$!
sleep "${WAIT:-8}"
# Removed first: spectacle can fail without an error status, and an old picture must not pass for a new one.
rm -f "$out/$name.png"
# A demo that already ended would leave spectacle the active window of something else.
kill -0 $demo 2>/dev/null || { echo "shoot.sh: the demo ended before the capture of $name:" >&2; cat "$log" >&2; exit 1; }
timeout 60 spectacle -b -a -n -o "$out/$name.png" > /dev/null 2>&1
kill -TERM $demo
wait $demo
[ -s "$out/$name.png" ] || { echo "shoot.sh: no picture was taken for $name:" >&2; cat "$log" >&2; exit 1; }
