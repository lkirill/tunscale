#!/bin/bash
# From the Tunscale checkout, build with Rust >=1.95 and no system installation.
set -euo pipefail
cd "$(dirname "$0")/../../.."
if [[ -f build/phase1/env.sh ]]; then source build/phase1/env.sh; fi
base="$PWD/build/phase1/mesh"
rev=086b2326643da32bd0e8bc314bab0e0b5ced8d5a
if [[ ! -d "$base/source/.git" ]]; then
    git init "$base/source"
    git -C "$base/source" fetch --depth 1 https://github.com/GeiserX/tailscaled-rs.git "$rev"
    git -C "$base/source" checkout --detach "$rev"
fi
[[ "$(git -C "$base/source" rev-parse HEAD)" == "$rev" ]] || {
    echo 'Unexpected tailscaled-rs checkout in build/phase1/mesh/source' >&2
    exit 1
}
export CARGO_HOME="$base/cargo" CARGO_NET_GIT_FETCH_WITH_CLI=true CARGO_PROFILE_DEV_DEBUG=0
cd "$base/source"
case "${1-}" in
    '') cargo build --locked --bins ;;
    --check-tun) cargo check --locked --features tun --bins ;;
    *) echo 'Usage: build.sh [--check-tun]' >&2; exit 2 ;;
esac
