#!/bin/bash
# Test the exact staged host backend with a simulated macOS command runner.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -f build/phase1/env.sh ]]; then source build/phase1/env.sh; fi
out=build/phase2/route-tests
mkdir -p "$out"
cat > "$out/Cargo.toml" <<'TOML'
[package]
name = "tunscale-route-tests"
version = "0.1.0"
edition = "2024"
[lib]
path = "../tailscale-rs/ts_host_net/src/lib.rs"
[dependencies]
ipnet = "2"
libc = "0.2"
tracing = "0.1"
serde_json = "1"
thiserror = "2"
if-addrs = "0.15"
TOML
cargo test --manifest-path "$out/Cargo.toml" --lib macos::tests::
