#!/bin/bash
# Keep upstream intact. Build only vpn-openvpn and its example client.
set -euo pipefail
cd "$(dirname "$0")/../../.."
source build/phase1/env.sh
src="$PWD/build/phase1/ovpn/omnitun"
rev=7de775481e387ef5189369f830a7d9d49aa86dae
if [ ! -e "$src" ]; then
    git init -q "$src"
    git -C "$src" fetch --depth 1 https://github.com/GarageDeveloper/omnitun.git "$rev"
    git -C "$src" checkout --detach "$rev"
fi
cd "$src"
[ "$(git rev-parse HEAD)" = "$rev" ] || { echo "Expected Omnitun at $rev" >&2; exit 1; }
cargo build --locked -p vpn-openvpn --example openvpn-interop
cargo test --locked -p vpn-openvpn --lib
