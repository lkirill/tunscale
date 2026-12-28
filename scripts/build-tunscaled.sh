#!/bin/bash
# Bundled daemon. Never write into the installed service tree.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -f build/phase1/env.sh ]]; then source build/phase1/env.sh; fi
src="$PWD/build/phase1/ovpn/omnitun"
rev=7de775481e387ef5189369f830a7d9d49aa86dae
if [[ ! -e "$src" ]]; then
    git init -q "$src"
    git -C "$src" fetch --depth 1 https://github.com/GarageDeveloper/omnitun.git "$rev"
    git -C "$src" checkout --detach "$rev"
fi
[[ "$(git -C "$src" rev-parse HEAD)" == "$rev" ]] || { echo "unexpected Omnitun revision" >&2; exit 1; }
out="$PWD/build/phase2"
ovpn="$out/omnitun"
stats="$PWD/tunscaled/openvpn-stats.patch"
udp="$PWD/tunscaled/openvpn-udp.patch"
revision="$rev-$(cat "$stats" "$udp" | shasum -a 256 | cut -d' ' -f1)"
if [[ ! -f "$ovpn/.revision" || "$(cat "$ovpn/.revision")" != "$revision" ]]; then
    mkdir -p "$out"
    tmp=$(mktemp -d "$out/ovpn.XXXXXX")
    git -C "$src" archive "$rev" | tar -xf - -C "$tmp"
    (cd "$tmp" && patch -s -p1 < "$stats" && patch -s -p1 < "$udp")
    echo "$revision" > "$tmp/.revision"
    if [[ -e "$ovpn" ]]; then mv "$ovpn" "$tmp.previous"; fi
    mv "$tmp" "$ovpn"
fi
# Stage the pinned source separately. Never edit Cargo's shared git checkout.
mesh_rev=6a86a09ef72618ea4df0bcd1e8396c2789b0d0a9
mesh="$out/tailscale-rs"
patchfile="$PWD/tunscaled/derp-http.patch"
macpatch="$PWD/tunscaled/macos-exit.patch"
dnspatch="$PWD/tunscaled/macos-dns.patch"
stamp="$mesh_rev-$(cat "$patchfile" "$macpatch" "$dnspatch" | shasum -a 256 | cut -d' ' -f1)"
if [[ ! -f "$mesh/.revision" || "$(cat "$mesh/.revision")" != "$stamp" ]]; then
    mkdir -p "$out"
    stage=$(mktemp -d "$out/mesh.XXXXXX")
    cache=("${CARGO_HOME:-$HOME/.cargo}"/git/checkouts/tailscale-rs-*/"${mesh_rev:0:7}")
    if [[ -d "${cache[0]}" ]]; then
        repo="${cache[0]}"
    else
        repo="$out/mesh-upstream"
        git init -q "$repo"
        git -C "$repo" fetch --depth 1 https://github.com/GeiserX/tailscale-rs.git "$mesh_rev"
    fi
    git -C "$repo" archive "$mesh_rev" | tar -xf - -C "$stage"
    (cd "$stage" && patch -s -p1 < "$patchfile" && patch -s -p1 < "$macpatch" && patch -s -p1 < "$dnspatch")
    echo "$stamp" > "$stage/.revision"
    if [[ -e "$mesh" ]]; then mv "$mesh" "$stage.previous"; fi
    mv "$stage" "$mesh"
fi
export CARGO_TARGET_DIR="$out/target"
cargo build --manifest-path tunscaled/Cargo.toml --release --locked
install -m 755 "$CARGO_TARGET_DIR/release/tunscaled" "$out/tunscaled.new"
codesign --force --sign - --identifier net.tunscale.tunscaled "$out/tunscaled.new"
codesign --verify --strict "$out/tunscaled.new"
mv "$out/tunscaled.new" "$out/tunscaled"
ls -lh "$out/tunscaled"
