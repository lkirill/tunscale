#!/bin/bash
# Non-root only. Never register a launchd job or change the real network.
set -euo pipefail
[[ $EUID -ne 0 ]]
cd "$(dirname "$0")/.."
app="$PWD/build/Tunscale.app"
tmp=$(mktemp -d /tmp/tunscale-service.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
export DESTDIR="$tmp"
dest="$tmp/Applications"
mkdir "$dest"
scripts/install-app.sh "$dest"
app="$dest/Tunscale.app"
tool="$app/Contents/Resources/service/tunscaled-service"
# Reproduce a merged copy with resources removed in this release.
for old in setup.sh net.tunscale.tailscaled.plist net.tunscale.openvpn.plist tunscale openvpn-dns; do
    touch "$app/Contents/Resources/service/$old"
done
if "$tool" install "$(id -u)" >/dev/null 2>&1; then exit 1; fi
scripts/install-app.sh "$dest"
diff -qr build/Tunscale.app "$app"
echo "PASS: replaced merged bundle and verified installed signature"
for folder in Helpers Resources/service Library/LaunchDaemons; do
    files=("$app/Contents/$folder/"*)
    [[ ${#files[@]} -eq 1 ]]
done
label=net.tunscale.tunscaled
job="$tmp/Library/LaunchDaemons/$label.plist"
helper="$tmp/Library/PrivilegedHelperTools/$label"
hash() { codesign -dv -vvv "$1" 2>&1 | sed -n 's/^CDHash=//p'; }
template="$app/Contents/Library/LaunchDaemons/$label.plist"
plutil -lint "$template"
# Simulate archive metadata in the temporary bundle only.
xattr -w com.apple.quarantine '0181;00000000;;' "$template"
codesign --verify --deep --strict "$app"
for step in install update; do
    "$tool" install "$(id -u)"
    cmp "$helper" "$app/Contents/Helpers/tunscaled"
    [[ "$(xattr -p com.apple.quarantine "$template")" == '0181;00000000;;' ]]
    if xattr -p com.apple.quarantine "$job" >/dev/null 2>&1; then
        echo "launchd would reject the generated plist" >&2
        exit 1
    fi
    [[ "$(plutil -extract Label raw -o - "$job")" == "$label" ]]
    [[ "$(plutil -extract ProgramArguments.0 raw -o - "$job")" == "/Library/PrivilegedHelperTools/$label" ]]
    [[ "$(plutil -extract ProgramArguments.1 raw -o - "$job")" == serve-service ]]
    [[ "$(plutil -extract ProgramArguments.2 raw -o - "$job")" == "$(id -u)" ]]
    [[ "$(plutil -extract ProgramArguments.3 raw -o - "$job")" == "$(hash "$app")" ]]
    [[ "$(stat -f %Lp "$job")" == 644 && "$(stat -f %Lp "$helper")" == 755 ]]
done
if "$helper" serve-service >/dev/null 2>&1; then exit 1; fi
"$tool" remove "$(id -u)"
[[ ! -e "$helper" && ! -e "$job" ]]
echo "PASS: staged install, update, user and client pin, removal"
clang -framework Security -framework CoreFoundation tunscaled/src/client_identity.c tunscaled/tests/client_identity.c -o "$tmp/peer"
cd "$tmp"
for name in net.tunscale.app net.tunscale.unrelated; do
    codesign -f -s - --options runtime -i "$name" peer
    want=0
    if [[ "$name" == net.tunscale.app ]]; then want=1; fi
    ./peer "$(hash peer)" "$want"
done
echo "PASS: peer audit token, signed identity and rejection of wrong hashes"
