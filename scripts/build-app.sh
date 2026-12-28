#!/bin/bash
# Release app with the embedded tunscaled service.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
scripts/build-tunscaled.sh
app=build/Tunscale.app
swift build -c release >build/app-build.log 2>&1 || { grep 'error:' build/app-build.log | sort -u; exit 1; }
out=$(swift build -c release --show-bin-path)
rm -rf "$app" build/Tunscale.iconset
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/service"
mkdir -p "$app/Contents/Helpers" "$app/Contents/Library/LaunchDaemons"
cp packaging/net.tunscale.tunscaled.plist "$app/Contents/Library/LaunchDaemons/"
cp build/phase2/tunscaled "$app/Contents/Helpers/tunscaled"
cp LICENSE NOTICE tunscaled/OMNITUN-LICENSE "$app/Contents/Resources/"
python3 scripts/notices.py > "$app/Contents/Resources/ThirdPartyNotices.txt"
cp "$out/Tunscale" "$app/Contents/MacOS/"
cp packaging/Info.plist "$app/Contents/"
cp packaging/service/tunscaled-service "$app/Contents/Resources/service/"
"$out/tunscale-render" iconset build/Tunscale.iconset
iconutil -c icns -o "$app/Contents/Resources/Tunscale.icns" build/Tunscale.iconset
codesign --force --options runtime --sign - "$app"
codesign --verify --deep --strict "$app"
echo "built $app"
