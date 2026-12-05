#!/bin/sh
# Run from an MSYS2 UCRT64 shell.
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
cd "$root"
zig build -Doptimize=ReleaseSafe -Dupdate-key="${ACTUON_UPDATE_KEY:-}"
dir=zig-out/actuon-windows
rm -rf "$dir"
mkdir -p "$dir"
# The .pdb names the functions in crash.txt traces.
cp zig-out/bin/actuon.exe zig-out/bin/actuon.pdb LICENSE assets/fonts/LICENSE-SUITE.txt assets/fonts/LICENSE-NotoCJK.txt docs/licenses.md "$dir/"
ldd zig-out/bin/actuon.exe | awk '$3 ~ /ucrt64/ { print $3 }' | sort -u | xargs -I{} cp {} "$dir/"
# Catches a DLL the bundle missed; the system PATH hides the UCRT64 shell's copy.
PATH="/c/Windows/System32" "$dir/actuon.exe" --version >/dev/null
(cd zig-out && zip -r actuon-windows.zip actuon-windows)
