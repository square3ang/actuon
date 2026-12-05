#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
out="$root/zig-out/package"
app="$out/actuon.app"
cd "$root"
zig build -Doptimize=ReleaseSafe -Dupdate-key="${ACTUON_UPDATE_KEY:-}"
rm -rf "$out"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources"
cp zig-out/bin/actuon "$app/Contents/MacOS/actuon"
cp packaging/macos/Info.plist "$app/Contents/Info.plist"
cp LICENSE assets/fonts/LICENSE-SUITE.txt assets/fonts/LICENSE-NotoCJK.txt docs/licenses.md "$app/Contents/Resources/"
ver=$(sed -n 's/.*\.version = "\([^"]*\)".*/\1/p' build.zig.zon)
[ -n "$ver" ] || { echo "missing version in build.zig.zon" >&2; exit 1; }
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $ver" -c "Set :CFBundleShortVersionString $ver" "$app/Contents/Info.plist"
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
