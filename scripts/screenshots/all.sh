#!/bin/sh
# Takes every screenshot of docs/screenshots that can be scripted; OUT and KUICKSHARE_THEME=dark go through to shoot.sh and demo.sh.
# build/screenshots.sh runs it in a nested KWin. On the host desktop, close other windows first:
# the active window is what gets captured, with the decoration of the desktop.
# pair.png needs a click and is taken by hand: Preferences > Pair a device, then capture the dialog.
set -e
here=$(cd "$(dirname "$0")" && pwd)
"$here/shoot.sh" send --page send
"$here/shoot.sh" send-files --page send photo-1.jpg photo-2.jpg notes.pdf
"$here/shoot.sh" transfers --page transfers
"$here/shoot.sh" preferences --page settings
