#!/bin/bash
# Replace the entire signed bundle. Merging copies can leave obsolete sealed resources.
set -euo pipefail
cd "$(dirname "$0")/.."
src="$PWD/build/Tunscale.app"
dest="${1:-/Applications}"
[[ $EUID -ne 0 && "$dest" == /* && -d "$dest" ]]
app="$dest/Tunscale.app"
[[ ! -L "$app" && "$src" != "$app" ]]
codesign --verify --deep --strict "$src"
stage=$(mktemp -d "$dest/.tunscale-update.XXXXXX")
ditto "$src" "$stage/Tunscale.app"
codesign --verify --deep --strict "$stage/Tunscale.app"
if [[ -e "$app" ]]; then
    [[ -d "$app" && -f "$app/Contents/MacOS/Tunscale" ]]
    mv "$app" "$stage/previous"
fi
if ! mv "$stage/Tunscale.app" "$app" || ! codesign --verify --deep --strict "$app"; then
    if [[ -e "$app" ]]; then mv "$app" "$stage/failed"; fi
    if [[ -d "$stage/previous" ]]; then mv "$stage/previous" "$app"; fi
    echo "Installation failed. Check $stage" >&2
    exit 1
fi
if [[ -d "$stage/previous" ]]; then
    echo "Backup: $stage/previous"
else
    rmdir "$stage"
fi
echo "Verified $app"
