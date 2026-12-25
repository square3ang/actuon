#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
appdir=$(mktemp -d)/AppDir
cd "$root"
if [ -n "${1:-}" ]; then
    install -Dm755 "$1" "$appdir/usr/bin/actuon"
else
    mkdir -p "$appdir/usr/bin"
    blood build actuon_client.main --release -o "$appdir/usr/bin/actuon"
fi
install -Dm644 packaging/linux/io.github.square3ang.actuon.desktop "$appdir/usr/share/applications/io.github.square3ang.actuon.desktop"
install -Dm644 packaging/linux/io.github.square3ang.actuon.svg "$appdir/usr/share/icons/hicolor/scalable/apps/io.github.square3ang.actuon.svg"
install -Dm644 LICENSE "$appdir/usr/share/licenses/actuon/LICENSE"
install -Dm644 assets/fonts/LICENSE-SUITE.txt "$appdir/usr/share/licenses/actuon/LICENSE-SUITE.txt"
install -Dm644 assets/fonts/LICENSE-NotoCJK.txt "$appdir/usr/share/licenses/actuon/LICENSE-NotoCJK.txt"
install -Dm644 docs/licenses.md "$appdir/usr/share/licenses/actuon/licenses.md"
# linuxdeploy's bundled strip cannot read .relr.dyn, and its patchelf breaks libleancrypto.so.1.9.
NO_STRIP=1 linuxdeploy --appdir "$appdir"
if [ -e /usr/lib/libleancrypto.so.1.9 ]; then
    install -Dm755 "$(readlink -f /usr/lib/libleancrypto.so.1.9)" "$appdir/usr/lib/libleancrypto.so.1.9"
fi
install -Dm644 assets/brand/icon.png "$appdir/io.github.square3ang.actuon.png"
appimagetool "$appdir" actuon-x86_64.AppImage
test -s ./actuon-x86_64.AppImage
