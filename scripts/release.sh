#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -m)" == arm64 ]] || { echo "Release builds require Apple Silicon" >&2; exit 1; }
version=$(plutil -extract CFBundleShortVersionString raw -o - packaging/Info.plist)
tag="${1:-v$version-beta.2}"
[[ "$tag" == "v$version" || "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-beta\.[0-9]+$ && "$tag" == "v$version-beta."* ]] || {
    echo "Expected v$version or v$version-beta.N" >&2
    exit 1
}
scripts/check.sh
export CARGO_TARGET_DIR="$PWD/build/phase2/target"
cargo test --release --locked --manifest-path tunscaled/Cargo.toml
cd build
name="Tunscale-$tag-macOS-arm64.dmg"
tmp=$(mktemp -d "$PWD/package.XXXXXX")
mount="$tmp/mounted"
mounted=0
cleanup() {
    if (( mounted )); then
        hdiutil detach "$mount" || return 1
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT
mkdir "$tmp/image" "$mount" "$tmp/check"
ditto --noextattr --noacl Tunscale.app "$tmp/image/Tunscale.app"
ln -s /Applications "$tmp/image/Applications"
hdiutil create -quiet -volname Tunscale -fs HFS+ -format UDZO -srcfolder "$tmp/image" "$tmp/$name"
hdiutil verify "$tmp/$name"
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$mount" "$tmp/$name"
mounted=1
[[ "$(readlink "$mount/Applications")" == /Applications ]]
codesign --verify --deep --strict "$mount/Tunscale.app"
app="$tmp/check/Tunscale.app"
ditto "$mount/Tunscale.app" "$app"
hdiutil detach "$mount"
mounted=0
codesign --verify --deep --strict "$app"
codesign --verify --strict "$app/Contents/Helpers/tunscaled"
for bin in MacOS/Tunscale Helpers/tunscaled; do
    [[ "$(lipo -archs "$app/Contents/$bin")" == arm64 ]]
done
test -s "$app/Contents/Resources/ThirdPartyNotices.txt"
diff -qr Tunscale.app "$app"
mv "$tmp/$name" .
shasum -a 256 "$name" > "$name.sha256"
shasum -a 256 -c "$name.sha256"
