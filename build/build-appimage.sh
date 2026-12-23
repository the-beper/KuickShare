#!/bin/sh
# Builds dist/KuickShare-x86_64.AppImage (no version in the name: releases/latest/download/ stays a stable link) and its .zsync file, the "Anylinux" way
# (https://github.com/pkgforge-dev/Anylinux-AppImages): a self-contained AppImage that ships its own ld.so, libc,
# Qt 6, KF6 and QML modules, so it runs on any distribution, including NixOS and musl ones (Alpine), without FHS.
#
# Pipeline:
#   1. In the Arch container (build/appimage/Containerfile.arch) cargo builds kuickshared and cmake builds kuickshare.
#   2. quick-sharun (pinned by SHA-256 in the Containerfile; it pins and checks sharun, appimagetool and the
#      other helpers it downloads) bundles both binaries with their libraries, the Qt and KF6 plugins (the
#      platform theme plasma-integration, so the app follows the host's Breeze theme) and the few QML modules
#      the UI imports. strace mode finds what is dlopened. The parts of those modules KuickShare never loads are
#      then removed, and build/appimage/shrink_icu_data.py cuts the ICU data to collation and the locale and
#      time-zone names of our languages.
#   3. Our .mo catalogs, icons, notifyrc, metainfo, the license files (build/license-files.txt) and the AppRun hook
#      (build/appimage/anylinux.hook: Breeze theming) are added, and build/appimage/bundled_licenses.py adds the notices,
#      versions and source locations of everything bundled from Arch packages.
#   4. appimagetool writes the AppImage with update information and the .zsync file.
# The Podman volume "kuickshare-appimage" caches the cargo registry; "podman volume rm kuickshare-appimage" clears it.
# Nothing is installed on the host.
# KUICKSHARE_UPDATE_CHANNEL (optional) is the release the embedded update information follows: latest (the default, for CI and the stable
# releases) or the tag vX.Y.Z-rc.N of a release candidate, whose AppImage then is never offered an update (an updater looks at its own
# tag, and the stable release is not a newer version of it). The release workflow passes the tag for a candidate.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
channel=${KUICKSHARE_UPDATE_CHANNEL-latest}
printf '%s\n' "$channel" | grep -Eq '^(latest|v[0-9]+\.[0-9]+\.[0-9]+-rc\.[1-9][0-9]*)$' || { echo "KUICKSHARE_UPDATE_CHANNEL must be latest or a tag vX.Y.Z-rc.N, not '$channel'" >&2; exit 2; }

if [ ! -e /run/.containerenv ]; then
    image=localhost/kuickshare-appimage:arch
    podman image exists "$image" || podman build -t "$image" -f "$root/build/appimage/Containerfile.arch" "$root/build/appimage"
    podman volume exists kuickshare-appimage || podman volume create kuickshare-appimage >/dev/null
    exec podman run --rm -i --userns=keep-id --network=host --security-opt label=disable \
        -e HOME=/cache/home -e CARGO_HOME=/cache/cargo -e KUICKSHARE_UPDATE_CHANNEL \
        -v kuickshare-appimage:/cache -v "$root:$root" -w "$root" \
        "$image" "$root/build/build-appimage.sh"
fi

# ---- inside the Arch container ----
arch=x86_64
export CARGO_TARGET_DIR=$root/dist/tmp/arch-target
mkdir -p /cache/home dist/tmp
cargo build --release --locked
cmake -S src/shell -B dist/tmp/arch-cmake -G Ninja -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTING=OFF >/dev/null
cmake --build dist/tmp/arch-cmake

stage=$root/dist/tmp/arch-stage
export APPDIR=$root/dist/tmp/arch-appdir
rm -rf "$stage" "$APPDIR"
mkdir -p "$stage"
install -m755 "$CARGO_TARGET_DIR/release/kuickshared" dist/tmp/arch-cmake/kuickshare "$stage/"

app=io.github.the_beper.KuickShare

# QML modules: only what src/shell/qml imports, with their dependencies. DEPLOY_QML=1 would copy the whole system
# QML tree (about 450 MB with KWin, Plasma, multimedia, ...). Add a directory here if a QML error shows up
# ("module ... is not installed"; run the AppImage with QT_FORCE_STDERR_LOGGING=1 to see it).
q=/usr/lib/qt6/qml
export DEPLOY_QML=0
ADD_DIR="
$q/QtCore
$q/QtQml
$q/QtQuick
$q/Qt
$q/org/kde/kirigami
$q/org/kde/kirigamiaddons
$q/org/kde/desktop
$q/org/kde/qqc2desktopstyle
$q/org/kde/iconthemes
$q/org/kde/coreaddons
$q/org/kde/i18n
$q/org/kde/ksvg
$q/org/kde/config
$q/org/kde/guiaddons
$q/org/kde/kquickcontrols
$q/org/kde/kquickcontrolsaddons
$q/org/kde/private
$q/org/kde/sonnet
"
for d in "$q/org/kde/union" /usr/lib/qt6/plugins/union /usr/lib/qt6/plugins/kf6/kirigami/platform; do
    [ -d "$d" ] && ADD_DIR="$ADD_DIR
$d"
done
export ADD_DIR
# No GPU drivers in the bundle: Qt Quick uses the host's, as for any native app.
export USE_HOST_DRIVERS_EXPERIMENTAL=1
# strace mode starts kuickshare for a few seconds to see which libraries it dlopens.
export STRACE_BINARY=kuickshare STRACE_FLAGS=--background QT_QPA_PLATFORM=offscreen
export DESKTOP=$root/data/$app.desktop ICON=$root/data/icons/hicolor/scalable/apps/$app.svg
export TMPDIR
TMPDIR=$(mktemp -d) # fresh each build: quick-sharun checks the hash of what it downloads, not of cached files
trap 'rm -rf "$TMPDIR"' EXIT

dbus-run-session -- quick-sharun "$stage/kuickshare" "$stage/kuickshared"

# The shell starts the core through its sharun link bin/kuickshared (CoreBridge::startCore), so it runs on the bundled libc.
[ -e "$APPDIR/bin/kuickshare" ] && [ -e "$APPDIR/bin/kuickshared" ] || { echo "binaries missing in $APPDIR" >&2; exit 1; }
# quick-sharun flags a debug-path string inside the Rust binary as a hardcoded path and adds a hook that makes a
# symlink in /tmp for it. Nothing reads that path, so drop the hook.
rm -f "$APPDIR/bin/01-path-mapping-hardcoded.hook"

# Remove what the copied Qt modules carry and KuickShare never loads, with the libraries only those parts need:
# - Qt Virtual Keyboard, an on-screen keyboard for touch devices, loaded only with QT_IM_MODULE=qtvirtualkeyboard.
# - The Material, Universal, Imagine and FluentWinUI3 Controls styles and Qt.labs.StyleKit: main.cpp picks org.kde.desktop, and Basic and Fusion stay for a QT_QUICK_CONTROLS_STYLE the user sets.
# - The Qt Wayland compositor. qt6-wayland stays in the image for wayland-decoration-client/libadwaita.so, the title bar Qt draws on GNOME; the Wayland client is part of qt6-base.
# - The platform plugins for devices without a desktop (eglfs, linuxfb, vkkhrdisplay, vnc, minimalegl), with the libraries only they need; xcb and wayland run the app, offscreen the tests. libdrm stays: quick-sharun lists it among the libraries of the host's GPU drivers.
# - Qt's own translations into the languages KuickShare has no catalog for.
# The build fails if a library left in the AppDir still needs a removed one.
lib=$APPDIR/lib
qt=$lib/qt6
removed=$(mktemp)
for f in "$lib"/libQt6VirtualKeyboard* "$lib"/libQt6HunspellInputMethod.so* "$lib"/libhunspell-*.so* \
    "$lib"/libQt6QuickControls2Material* "$lib"/libQt6QuickControls2Universal* "$lib"/libQt6QuickControls2Imagine* \
    "$lib"/libQt6QuickControls2FluentWinUI3* "$lib"/libQt6LabsStyleKit* \
    "$lib"/libQt6WaylandCompositor* "$lib"/libQt6WaylandEglCompositorHwIntegration* \
    "$lib"/libQt6EglFSDeviceIntegration.so* "$lib"/libinput.so* "$lib"/libwacom.so* "$lib"/liblua*.so* \
    "$lib"/libgudev-1.0.so* "$lib"/libevdev.so* "$lib"/libmtdev.so* "$lib"/libts.so*; do
    [ -e "$f" ] || continue
    readelf -d "$f" | sed -n 's/.*(SONAME).*\[\(.*\)\]/\1/p' >>"$removed"
    rm -f "$f"
done
[ -s "$removed" ] || { echo "no library to remove was found: has the AppDir layout changed?" >&2; exit 1; }
rm -rf "$qt/qml/QtQuick/VirtualKeyboard" "$qt/plugins/platforminputcontexts/libqtvirtualkeyboardplugin.so" \
    "$qt/qml/QtQuick/Controls/Material" "$qt/qml/QtQuick/Controls/Universal" "$qt/qml/QtQuick/Controls/Imagine" \
    "$qt/qml/QtQuick/Controls/FluentWinUI3" "$qt/qml/Qt/labs/StyleKit" "$qt/plugins/wayland-graphics-integration-server" \
    "$qt/plugins/platforms/libqeglfs.so" "$qt/plugins/platforms/libqlinuxfb.so" "$qt/plugins/platforms/libqvkkhrdisplay.so" \
    "$qt/plugins/platforms/libqvnc.so" "$qt/plugins/platforms/libqminimalegl.so"
for f in "$qt"/translations/*.qm; do
    keep=
    for lang in $(cat po/LINGUAS); do
        case ${f##*/} in *_"$lang".qm | *_"${lang%%_*}".qm) keep=1 ;; esac
    done
    [ -n "$keep" ] || rm -f "$f"
done
broken=$(find "$APPDIR" -type f \( -name '*.so*' -o -perm -u+x \) -exec readelf -d {} + 2>/dev/null \
    | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | sort -u | grep -Fxf "$removed" || true)
[ -z "$broken" ] || { echo "a bundled file still needs a removed library: $broken" >&2; exit 1; }
# The ICU data library holds the data of every language; keep collation and the names of ours.
python3 -I build/appimage/shrink_icu_data.py "$lib"/libicudata.so.*.* po/LINGUAS

# App data where Qt and KDE look: XDG_DATA_DIRS includes $APPDIR/share.
share=$APPDIR/share
mkdir -p "$share/locale" "$share/knotifications6" "$share/metainfo" "$share/icons/hicolor/scalable/apps" "$share/icons/hicolor/symbolic/apps"
# Translations: compile the catalogs to the layout KDE looks for (msgfmt --check-format fails on a broken format string).
for lang in $(cat po/LINGUAS); do
    mkdir -p "$share/locale/$lang/LC_MESSAGES"
    msgfmt --check-format -o "$share/locale/$lang/LC_MESSAGES/kuickshare.mo" "po/$lang.po"
done
cp data/kuickshare.notifyrc "$share/knotifications6/"
cp "data/$app.metainfo.xml" "$share/metainfo/"
cp "data/icons/hicolor/scalable/apps/$app.svg" "$share/icons/hicolor/scalable/apps/"
cp "data/icons/hicolor/symbolic/apps/$app-symbolic.svg" "$share/icons/hicolor/symbolic/apps/"
mkdir -p "$share/licenses/$app"
for f in $(grep -v '^#' build/license-files.txt); do cp "$f" "$share/licenses/$app/"; done
# The Breeze icons are compiled into libKF6BreezeIcons, which KIconThemes registers at startup, so the package's breeze-icons.rcc would be a second copy. Only the theme index and the colour schemes are copied, for hosts without KDE; a host's own Breeze is found as well.
mkdir -p "$share/icons/breeze" "$share/icons/breeze-dark"
cp /usr/share/icons/breeze/index.theme "$share/icons/breeze/"
cp /usr/share/icons/breeze-dark/index.theme "$share/icons/breeze-dark/"
cp -r /usr/share/color-schemes "$share/"
[ -d /usr/share/union ] && cp -r /usr/share/union "$share/"

install -m755 build/appimage/anylinux.hook "$APPDIR/bin/00-kuickshare.hook"
python3 -I build/appimage/bundled_licenses.py "$APPDIR"

mkdir -p dist
out=KuickShare-$arch.AppImage
rm -f "dist/$out" "dist/$out.zsync"
OUTPATH=$root/dist OUTNAME=$out \
    UPINFO="gh-releases-zsync|the-beper|KuickShare|$channel|$out.zsync" \
    quick-sharun --make-appimage
[ -f "dist/$out.zsync" ] || { echo "no .zsync file was written" >&2; exit 1; }
"dist/$out" --appimage-updateinfo | grep -qx "gh-releases-zsync|the-beper|KuickShare|$channel|$out.zsync" || { echo "wrong update information" >&2; exit 1; }
echo "Built dist/$out ($(du -h "dist/$out" | cut -f1))"
