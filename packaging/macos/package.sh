#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
out="$root/zig-out/package"
app="$out/actuon.app"
cd "$root"
deps=${1:-}
set -- -Doptimize=ReleaseSafe -Dupdate-key="${ACTUON_UPDATE_KEY:-}"
if [ -n "$deps" ]; then
    set -- "$@" install test-build -Dtarget=aarch64-macos.15.0 -Ddeps="$deps"
fi
zig build "$@"
rm -rf "$out"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources"
cp zig-out/bin/actuon "$app/Contents/MacOS/actuon"
cp LICENSE assets/fonts/LICENSE-SUITE.txt assets/fonts/LICENSE-NotoCJK.txt docs/licenses.md "$app/Contents/Resources/"
ver=$(sed -n 's/.*\.version = "\([^"]*\)".*/\1/p' build.zig.zon)
[ -n "$ver" ] || { echo "missing version in build.zig.zon" >&2; exit 1; }
sed "s/@VERSION@/$ver/g" packaging/macos/Info.plist > "$app/Contents/Info.plist"
if [ -n "$deps" ]; then
    bin="$app/Contents/MacOS/actuon"
    python3 packaging/bundle.py "$bin" "$deps/lib" "$app/Contents/Frameworks"
    "$deps/rcodesign" sign "$app"
    llvm-otool -l "$bin" | grep -q LC_CODE_SIGNATURE
    llvm-otool -L "$bin" "$app/Contents/Frameworks/"*.dylib > "$out/imports.txt"
    if grep -E '^[[:space:]]' "$out/imports.txt" | grep -Ev '^[[:space:]]+(/System/Library/|/usr/lib/|@loader_path/|@executable_path/../Frameworks/)'; then
        exit 1
    fi
    cd "$out"
    zip -qr actuon-macos.zip actuon.app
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
# Catches a broken rpath or a dylib dylibbundler missed before the bundle ships.
"$app/Contents/MacOS/actuon" --version >/dev/null
if [ -n "${CODESIGN_IDENTITY:-}" ]; then
    codesign --force --deep --options runtime --timestamp --entitlements packaging/macos/entitlements.plist --sign "$CODESIGN_IDENTITY" "$app"
fi
# The game updates itself from this zip; --norsrc keeps AppleDouble files out of the bundle.
ditto -c -k --norsrc --keepParent "$app" "$out/actuon-macos.zip"
hdiutil create -volname actuon -srcfolder "$app" -ov -format UDZO "$out/actuon.dmg"
if [ -n "${CODESIGN_IDENTITY:-}" ] && [ -n "${NOTARY_PROFILE:-}" ]; then
    codesign --force --timestamp --sign "$CODESIGN_IDENTITY" "$out/actuon.dmg"
    xcrun notarytool submit "$out/actuon.dmg" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$out/actuon.dmg"
fi
