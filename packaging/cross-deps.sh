#!/bin/bash
set -euo pipefail
target=$1
dest=$2
mkdir -p "$dest"
lock=$PWD/packaging/$target/deps.sha256
cd "$dest"

fetch() {
    local sha=$1 file=$2 url=$3
    shift 3
    if [[ ! -f $file ]]; then
        curl -fsSL --retry 4 "$@" "$url" -o "$file.part"
        mv "$file.part" "$file"
    fi
    echo "$sha  $file" | sha256sum -c -
}

if [[ $target == windows ]]; then
    while read -r sha pkg; do
        fetch "$sha" "$pkg" "https://repo.msys2.org/mingw/ucrt64/$pkg"
        tar -xf "$pkg" ucrt64
    done < "$lock"
    grep -qa PaAsio_ ucrt64/bin/libportaudio.dll
else
    fetch beee7212d265a6d2867d0236cc069314b38d5fb3486a6515734e76fa210c784c sdk.tar.xz \
        https://github.com/joseluisq/macosx-sdks/releases/download/26.1/MacOSX26.1.sdk.tar.xz
    mkdir -p sdk
    tar -xJf sdk.tar.xz --strip-components=1 -C sdk
    # Homebrew's arm64_sequoia bottles use a slash in place of @ in GHCR.
    while read -r sha pkg; do
        fetch "$sha" "$pkg.tgz" "https://ghcr.io/v2/homebrew/core/${pkg/@//}/blobs/sha256:$sha" -H 'Authorization: Bearer QQ=='
        tar -xf "$pkg.tgz" --strip-components=2 --wildcards '*/*/lib' '*/*/include'
    done < "$lock"
    fetch dbe85cedd8ee4217b64e9a0e4c2aef92ab8bcaaa41f20bde99781ff02e600002 rcodesign.tgz \
        https://github.com/indygreg/apple-platform-rs/releases/download/apple-codesign/0.29.0/apple-codesign-0.29.0-x86_64-unknown-linux-musl.tar.gz
    tar -xf rcodesign.tgz --strip-components=1 --wildcards '*/rcodesign'
    fetch d4221aa13fa26bf1ec395152a703739ef7b5d091e59c09ef0984b99ace14eddc hfs.deb \
        https://deb.debian.org/debian/pool/non-free/h/hfsprogs/hfsprogs_540.1.linux3-6_amd64.deb
    ar p hfs.deb data.tar.xz | tar -xJf - ./usr/sbin/mkfs.hfsplus
    fetch 56fbdc48ec110966342f0ecddd6f8f89202f4143ed2a3336e42bbf88f940850c dmg.tgz \
        https://github.com/planetbeing/libdmg-hfsplus/archive/7ac55ec64c96f7800d9818ce64c79670e7f02b67.tar.gz
    mkdir -p libdmg
    tar -xf dmg.tgz -C libdmg --strip-components=1
    # FileVault uses the old OpenSSL 1.0 API. We only write unencrypted images.
    sed -i '/INCLUDE(FindOpenSSL)/d' libdmg/dmg/CMakeLists.txt
    cmake -S libdmg -B dmg-build -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_C_FLAGS='-fcommon -std=gnu11'
    cmake --build dmg-build --target dmg-bin hfsplus -j4
fi
