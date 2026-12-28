#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $EUID -ne 0 ]]
scripts/build-tunscaled.sh
scripts/check-macos-routes.sh
if [[ -f build/phase1/env.sh ]]; then source build/phase1/env.sh; fi
export CARGO_TARGET_DIR="$PWD/build/phase2/target"
cargo test --manifest-path tunscaled/Cargo.toml --locked --release
python3 -B experiments/phase1/bench.py python3 -B tunscaled/tests/bench.py
TUNSCALE_STRICT_DERP=1 python3 -B experiments/phase1/bench.py python3 -B tunscaled/tests/derp.py "$PWD/build/phase2/tunscaled"
