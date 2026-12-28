#!/bin/bash
# Test the patched runtime after build-tunscaled.sh has staged it.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -f build/phase1/env.sh ]]; then source build/phase1/env.sh; fi
export CARGO_TARGET_DIR="$PWD/build/phase2/dns-tests" CARGO_PROFILE_TEST_DEBUG=0
args=(--locked --manifest-path build/phase2/tailscale-rs/ts_runtime/Cargo.toml --features tun --lib)
cargo test "${args[@]}" -- dns_forward_encrypted::tests:: magic_dns::tests:: tun_actor::tests::host_dns_
if [[ -n ${TUNSCALE_TEST_RESOLVER:-} ]]; then
    cargo test "${args[@]}" tunscale_dns_live_lookup -- --ignored
fi
