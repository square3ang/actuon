#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
deps=${1:-}
if [ "$#" -eq 3 ] && [ -n "$deps" ]; then
    out=$(mktemp -d)
    trap 'rm -rf "$out"' EXIT
elif [ "$#" -le 1 ]; then
    out="$root/zig-out/package"
    rm -rf "$out/actuon.app"
    rm -f "$out/actuon-macos.zip"
else
    echo "usage: $0 [deps [arm64-executable output.zip]]" >&2
    exit 2
fi
app="$out/actuon.app"
bin="$app/Contents/MacOS/actuon"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources"
if [ "$#" -eq 3 ]; then
    install -m755 "$2" "$bin"
elif [ -n "$deps" ]; then
    blood build actuon_client.main --release --target aarch64-apple-darwin -o "$bin"
else
    blood build actuon_client.main --release -o "$bin"
fi
cp LICENSE assets/fonts/LICENSE-SUITE.txt assets/fonts/LICENSE-NotoCJK.txt docs/licenses.md "$app/Contents/Resources/"
ver=$(sed -n 's/^const BUILD: .*version: "\([^"]*\)".*/\1/p' packages/client/src/ui/runtime.blood)
[ -n "$ver" ] || { echo "missing BUILD.version" >&2; exit 1; }
sed "s/@VERSION@/$ver/g" packaging/macos/Info.plist > "$app/Contents/Info.plist"
if [ -n "$deps" ]; then
    python3 packaging/bundle.py "$bin" "$deps/lib" "$app/Contents/Frameworks"
    "$deps/rcodesign" sign "$app"
    llvm-otool -l "$bin" | grep -q LC_CODE_SIGNATURE
    llvm-otool -L "$bin" "$app/Contents/Frameworks/"*.dylib > "$out/imports.txt"
    if grep -E '^[[:space:]]' "$out/imports.txt" | grep -Ev '^[[:space:]]+(/System/Library/|/usr/lib/|@loader_path/|@executable_path/../Frameworks/)'; then
        exit 1
    fi
    (cd "$out" && zip -qr actuon-macos.zip actuon.app)
    if [ "$#" -eq 3 ]; then
        mv "$out/actuon-macos.zip" "$3"
        exit 0
    fi
    cd "$out"
    hfs="$deps/dmg-build/hfs/hfsplus"
    truncate -s "$(( $(du -sm actuon.app | cut -f1) + 32 ))M" disk.hfs
    "$deps/usr/sbin/mkfs.hfsplus" -v actuon disk.hfs
    "$hfs" disk.hfs mkdir /actuon.app
    "$hfs" disk.hfs addall actuon.app /actuon.app
    "$hfs" disk.hfs chmod 755 /actuon.app/Contents/MacOS/actuon
    "$hfs" disk.hfs symlink /Applications /Applications
    "$deps/dmg-build/dmg/dmg" build disk.hfs actuon.dmg
    rm disk.hfs
    exit 0
fi
rpath='@executable_path/../Frameworks/'
dylibbundler -od -b -x "$app/Contents/MacOS/actuon" -d "$app/Contents/Frameworks" -p "$rpath"
# dylibbundler rewrites every existing LC_RPATH to -p, leaving duplicates that dyld rejects.
for f in "$app/Contents/MacOS/actuon" "$app/Contents/Frameworks/"*.dylib; do
    [ -f "$f" ] || continue
    n=$(otool -l "$f" | grep -Fc "path $rpath (offset" || true)
    [ "$n" -gt 1 ] || continue
    while [ "$n" -gt 1 ]; do
        install_name_tool -delete_rpath "$rpath" "$f"
        n=$((n - 1))
    done
    codesign --force --sign - "$f"
done
if [ -n "${CODESIGN_IDENTITY:-}" ]; then
    codesign --force --deep --options runtime --timestamp --entitlements packaging/macos/entitlements.plist --sign "$CODESIGN_IDENTITY" "$app"
else
    codesign --force --deep --sign - "$app"
fi
codesign --verify --strict --deep "$app"
# The game updates itself from this zip; --norsrc keeps AppleDouble files out of the bundle.
ditto -c -k --norsrc --keepParent "$app" "$out/actuon-macos.zip"
hdiutil create -volname actuon -srcfolder "$app" -ov -format UDZO "$out/actuon.dmg"
if [ -n "${CODESIGN_IDENTITY:-}" ] && [ -n "${NOTARY_PROFILE:-}" ]; then
    codesign --force --timestamp --sign "$CODESIGN_IDENTITY" "$out/actuon.dmg"
    xcrun notarytool submit "$out/actuon.dmg" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$out/actuon.dmg"
fi
