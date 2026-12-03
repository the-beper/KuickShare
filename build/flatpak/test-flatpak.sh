#!/bin/sh
# Smoke test of the Flatpak bundle in a throw-away container (no desktop: offscreen Qt, a private session bus,
# a fake tray watcher, the document portal but no desktop portal): install with non-default XDG folders, check the
# catalogs, the license files (build/license-files.txt) and the sandbox grants (build/flatpak/sandbox-permissions.txt), start,
# check the core answers on D-Bus, a `--background` start records "Start at login" in the app's settings without writing an
# autostart entry, the tray item registers, the Dolphin entry lands in the host folder, and file
# forwarding hands a file to the sandbox. Notifications, job progress, the file chooser and Dolphin itself need a
# real Plasma session.
# Usage: [KUICKSHARE_EXPECT_VERSION=1.2.3] build/flatpak/test-flatpak.sh dist/KuickShare-<arch>.flatpak
# KUICKSHARE_EXPECT_VERSION (optional): the version `--version` must print. main.cpp has no flag of its own: it comes
# from KAboutData::setupCommandLine, which prints "kuickshare <version>" (a "kuickshare: <version>" line is accepted too).
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
image=localhost/kuickshare-flatpak:fedora45

if [ ! -e /run/.containerenv ]; then
    bundle=$(readlink -f "$1")
    [ "$(podman info --format '{{.Host.Security.Rootless}}')" = true ] || { echo "test-flatpak.sh needs rootless podman" >&2; exit 1; }
    exec podman run --rm --security-opt unmask=ALL --cap-add SYS_ADMIN --cap-add NET_ADMIN --security-opt label=disable -e KUICKSHARE_EXPECT_VERSION \
        --device /dev/fuse -v kuickshare-flatpak:/var/lib/flatpak -v "$bundle:/bundle.flatpak:ro" -v "$root/build/flatpak/test-flatpak.sh:/test.sh:ro" \
        -v "$root/po/LINGUAS:/LINGUAS:ro" -v "$root/build/license-files.txt:/license-files.txt:ro" -v "$root/build/flatpak/sandbox-permissions.txt:/permissions.txt:ro" \
        -e XDG_RUNTIME_DIR=/run/user/0 \
        "$image" sh -c 'mkdir -p -m 700 /run/user/0 && exec dbus-run-session -- /test.sh /bundle.flatpak'
fi

id=io.github.the_beper.KuickShare
fail() { echo "FAIL: $*" >&2; exit 1; }
HOME=$(mktemp -d)
export HOME
trap 'flatpak kill "$id" 2>/dev/null; kill %1 2>/dev/null; rm -rf "$HOME"' EXIT
# Non-default XDG folders on the host, as some users have.
export XDG_DATA_HOME=$HOME/xdg-data XDG_CONFIG_HOME=$HOME/xdg-config
mkdir -p "$XDG_DATA_HOME" "$XDG_CONFIG_HOME"

flatpak install --user -y --noninteractive --bundle "$1" >/dev/null 2>&1 || fail "install"
echo "ok: installed"
# Every catalog inside the app itself: a bundle carries no Locale extension. test -s also fails on a dangling link.
langs=$(cat /LINGUAS)
[ -n "$langs" ] || fail "no languages in /LINGUAS (is po/LINGUAS mounted?)"
for l in $langs; do
    flatpak run --command=test "$id" -s "/app/share/locale/$l/LC_MESSAGES/kuickshare.mo" || fail "no catalog for $l inside the app"
done
echo "ok: catalogs"
for f in $(grep -v '^#' /license-files.txt); do
    flatpak run --command=test "$id" -s "/app/share/licenses/$id/${f##*/}" || fail "license file ${f##*/} missing inside the app"
done
echo "ok: license files"
# What the sandbox grants (the manifest's finish-args plus what the runtime adds): every section of the metadata but
# Application, Build and Extension *, keys and Context lists sorted, against build/flatpak/sandbox-permissions.txt; a grant
# changes only together with that file.
flatpak info --user --show-metadata "$id" | python3 -I -c '
import configparser, difflib, sys
c = configparser.ConfigParser(interpolation=None, delimiters=("=",))
c.optionxform = str
c.read_string(sys.stdin.read())
built = []
# Every section but those that describe the app and its build, so a grant in a section not listed here shows up too.
known = ["Context", "Session Bus Policy", "System Bus Policy", "Environment", "USB Devices"]
others = sorted(s for s in c.sections() if s not in known and s not in ("Application", "Build") and not s.startswith("Extension "))
for section in known + others:
    if not c.has_section(section):
        continue
    if built:
        built.append("\n")
    built.append("[%s]\n" % section)
    for key in sorted(c[section]):
        value = c[section][key]
        if section in ("Context", "USB Devices"):
            value = "".join(v + ";" for v in sorted(v for v in value.split(";") if v))
        built.append("%s=%s\n" % (key, value))
with open(sys.argv[1]) as f:
    expected = f.readlines()
sys.stdout.writelines(difflib.unified_diff(expected, built, "expected", "built"))
sys.exit(expected != built)
' /permissions.txt || fail "the sandbox permissions differ from build/flatpak/sandbox-permissions.txt (above)"
echo "ok: sandbox permissions"
if [ -n "${KUICKSHARE_EXPECT_VERSION:-}" ]; then
    out=$(flatpak run --env=QT_QPA_PLATFORM=offscreen "$id" --version 2>&1) || fail "--version failed: $out"
    printf '%s\n' "$out" | grep -qxF -e "kuickshare $KUICKSHARE_EXPECT_VERSION" -e "kuickshare: $KUICKSHARE_EXPECT_VERSION" \
        || fail "--version is not $KUICKSHARE_EXPECT_VERSION: $out"
    echo "ok: version $KUICKSHARE_EXPECT_VERSION"
fi

# A minimal StatusNotifierWatcher that records what registers with it.
python3 - >"$HOME/watcher.log" 2>&1 <<'PY' &
import sys
from gi.repository import Gio, GLib
XML = """<node><interface name="org.kde.StatusNotifierWatcher">
<method name="RegisterStatusNotifierItem"><arg type="s" direction="in"/></method>
<method name="RegisterStatusNotifierHost"><arg type="s" direction="in"/></method>
<property name="IsStatusNotifierHostRegistered" type="b" access="read"/>
<property name="ProtocolVersion" type="i" access="read"/>
<property name="RegisteredStatusNotifierItems" type="as" access="read"/>
</interface></node>"""
def call(conn, sender, path, iface, method, params, inv):
    print(method, params.unpack(), sender, flush=True)
    inv.return_value(None)
def prop(conn, sender, path, iface, name):
    return {"IsStatusNotifierHostRegistered": GLib.Variant("b", True), "ProtocolVersion": GLib.Variant("i", 0),
            "RegisteredStatusNotifierItems": GLib.Variant("as", [])}[name]
def acquired(conn, name):
    conn.register_object("/StatusNotifierWatcher", Gio.DBusNodeInfo.new_for_xml(XML).interfaces[0], call, prop, None)
Gio.bus_own_name(Gio.BusType.SESSION, "org.kde.StatusNotifierWatcher", Gio.BusNameOwnerFlags.NONE, acquired, None, None)
GLib.MainLoop().run()
PY
sleep 1

flatpak run --env=QT_QPA_PLATFORM=offscreen "$id" --background >"$HOME/app.log" 2>&1 &
owner() {
    gdbus call --session --dest "$id" --object-path /io/github/the_beper/KuickShare \
        --method org.freedesktop.DBus.Properties.Get io.github.the_beper.KuickShare1 DeviceName 2>/dev/null
}
for _ in $(seq 20); do owner >/dev/null && break; sleep 1; done
owner >/dev/null || { cat "$HOME/app.log"; fail "the core did not answer on D-Bus"; }
echo "ok: started, core answers: $(owner)"

# No desktop portal here, so a `--background` start must only record the login start in the app's own settings, and the app must write no autostart entry itself.
state=$HOME/.var/app/$id/config/kuickshare/autostart
[ "$(cat "$state" 2>/dev/null)" = on ] || fail "the --background start did not record Start at login as on in $state: $(cat "$state" 2>&1)"
find "$XDG_CONFIG_HOME/autostart" "$HOME/.var/app/$id/config/autostart" -name '*.desktop' 2>/dev/null | grep -q . && fail "the app wrote an autostart entry"
echo "ok: login start recorded in the app's settings, no autostart entry written"

menu=$XDG_DATA_HOME/kio/servicemenus/kuickshare-send.desktop
for _ in $(seq 10); do [ -e "$menu" ] && break; sleep 1; done
[ -x "$menu" ] || { cat "$HOME/app.log"; fail "Dolphin entry missing or not executable"; }
grep -q "^Exec=flatpak run --file-forwarding $id @@ %F @@$" "$menu" || fail "wrong Exec in the Dolphin entry: $(grep ^Exec= "$menu")"
echo "ok: Dolphin entry written for flatpak run, in the host's XDG_DATA_HOME"

for _ in $(seq 10); do grep -q RegisterStatusNotifierItem "$HOME/watcher.log" && break; sleep 1; done
grep -q RegisterStatusNotifierItem "$HOME/watcher.log" || fail "the tray item did not register with the watcher"
echo "ok: tray item registered"

echo hello > "$HOME/hello.txt"
out=$(flatpak run --file-forwarding --command=sh "$id" -c 'cat "$1"' _ @@ "$HOME/hello.txt" @@ 2>&1) || true
[ "$out" = hello ] || fail "file forwarding did not deliver the file: $out"
echo "ok: file forwarding"

# A second launch (what Dolphin does) hands its file to the running window and exits. With the
# headless background there is no window until one is opened below: start one offscreen first
# (it stays open, like a window would on a desktop), then the file launch hands over and ends.
flatpak run --env=QT_QPA_PLATFORM=offscreen "$id" >"$HOME/window.log" 2>&1 &
window() {
    gdbus call --session --dest org.kde.kuickshare --object-path /MainApplication \
        --method org.freedesktop.DBus.Properties.Get org.qtproject.Qt.QCoreApplication applicationVersion 2>/dev/null
}
for _ in $(seq 15); do window >/dev/null && break; sleep 1; done
window >/dev/null || { cat "$HOME/window.log"; fail "the window instance did not start"; }
timeout 30 flatpak run --env=QT_QPA_PLATFORM=offscreen --file-forwarding "$id" @@ "$HOME/hello.txt" @@ >/dev/null 2>&1 \
    || fail "the second launch did not hand over to the running instance"
echo "ok: second launch hands over"

[ -e "$HOME/.var/app/$id/data/kuickshare/identity.json" ] || fail "no identity under ~/.var/app"
echo "ok: data under ~/.var/app"

flatpak kill "$id"
echo "done"
