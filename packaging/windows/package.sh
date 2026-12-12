#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
deps=${1:-}
set -- -Doptimize=ReleaseSafe -Dupdate-key="${ACTUON_UPDATE_KEY:-}"
if [ -n "$deps" ]; then
    set -- "$@" install test-build -Dtarget=x86_64-windows-gnu -Ddeps="$deps/ucrt64"
fi
zig build "$@"
dir=zig-out/actuon-windows
rm -rf "$dir"
mkdir -p "$dir"
# The .pdb names the functions in crash.txt traces.
cp zig-out/bin/actuon.exe zig-out/bin/actuon.pdb LICENSE assets/fonts/LICENSE-SUITE.txt assets/fonts/LICENSE-NotoCJK.txt docs/licenses.md "$dir/"
if [ -n "$deps" ]; then
    python3 packaging/bundle.py "$dir/actuon.exe" "$deps/ucrt64/bin" "$dir"
    wine "$dir/actuon.exe" --version
else
    ldd zig-out/bin/actuon.exe | awk '$3 ~ /ucrt64/ { print $3 }' | sort -u | xargs -I{} cp {} "$dir/"
    PATH="/c/Windows/System32" "$dir/actuon.exe" --version >/dev/null
fi
rm -f zig-out/actuon-windows.zip
(cd zig-out && zip -r actuon-windows.zip actuon-windows)
