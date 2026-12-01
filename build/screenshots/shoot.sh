#!/bin/sh
# Inside the screenshots image (build/screenshots.sh runs it with the PNG folder and light or dark): starts a nested KWin on a virtual output and runs scripts/screenshots/all.sh in it
set -eu
out=$1
theme=$2
case $theme in
light | dark) ;;
*)
    echo "unknown colour scheme: $theme (light or dark)" >&2
    exit 2
    ;;
esac
export XDG_RUNTIME_DIR=/tmp/xdg HOME=/tmp/home
export XDG_CONFIG_HOME="$HOME/.config" XDG_DATA_HOME="$HOME/.local/share"
mkdir -p "$XDG_RUNTIME_DIR" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME/applications" "$HOME/share"
chmod 700 "$XDG_RUNTIME_DIR"
# KWin takes the title bar icon from the desktop file the window's app id names, and the icon from a data directory laid out as an install does
cp data/io.github.the_beper.KuickShare.desktop "$XDG_DATA_HOME/applications/"
cp -r data/icons "$HOME/share/"
export XDG_DATA_DIRS="$HOME/share:/usr/local/share:/usr/share"
# The scheme file in kdeglobals is what KWin's decoration reads; demo.sh writes the same for the app
case $theme in
light) cp /usr/share/color-schemes/BreezeLight.colors "$XDG_CONFIG_HOME/kdeglobals" ;;
dark) cp /usr/share/color-schemes/BreezeDark.colors "$XDG_CONFIG_HOME/kdeglobals" ;;
esac
# kwin_wayland carries a file capability, which a rootless container refuses to execute; a copy has none
cp /usr/bin/kwin_wayland "$XDG_RUNTIME_DIR/kwin_wayland"
# shellcheck disable=SC2016
exec dbus-run-session -- sh -c '
    set -eu
    log="$XDG_RUNTIME_DIR/kwin.log"
    "$XDG_RUNTIME_DIR/kwin_wayland" --virtual --no-lockscreen --width=1280 --height=832 --socket=kuickshare-shots >"$log" 2>&1 &
    kwin=$!
    # Whatever ends the run stops KWin, and a failure shows its log
    trap '\''status=$?; kill "$kwin" 2>/dev/null || true; [ "$status" = 0 ] || cat "$log" >&2; exit "$status"'\'' EXIT
    for _ in $(seq 50); do
        [ -S "$XDG_RUNTIME_DIR/kuickshare-shots" ] && break
        kill -0 "$kwin" 2>/dev/null || break
        sleep 0.2
    done
    [ -S "$XDG_RUNTIME_DIR/kuickshare-shots" ] || { echo "KWin did not start" >&2; exit 1; }
    # kscreen-doctor and spectacle talk to this KWin on this session bus; demo.sh gives the app its own private bus
    export WAYLAND_DISPLAY=kuickshare-shots OUT="$1" KUICKSHARE_THEME="$2"
    # 1280x832 at scale 1.2 and the window height of src/shell/qml/Main.qml (fixedHeight, at most 95% of the screen) give the 718x989 pictures of the docs; change them together. --scale of kwin_wayland does not reach the virtual output
    # The scale is set and read back until it holds, in case KWin is not ready for kscreen-doctor yet
    scaled=no
    for _ in $(seq 50); do
        if kscreen-doctor output.Virtual-0.scale.1.2 >/dev/null 2>&1 && kscreen-doctor -o 2>/dev/null | sed "s/\x1b\[[0-9;]*m//g" | grep -q "Scale: 1\.2$"; then
            scaled=yes
            break
        fi
        sleep 0.2
    done
    [ "$scaled" = yes ] || { echo "the virtual output did not take scale 1.2" >&2; exit 1; }
    QT_QPA_PLATFORM=wayland QT_STYLE_OVERRIDE=Breeze QT_QPA_PLATFORMTHEME=kde scripts/screenshots/all.sh
' sh "$out" "$theme"
