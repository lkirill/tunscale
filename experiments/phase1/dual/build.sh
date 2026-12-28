#!/bin/bash
# Add a mesh flow to a temporary copy of Omnitun's upstream interop example.
set -euo pipefail
cd "$(dirname "$0")/../../.."
source build/phase1/env.sh
base="$PWD/build/phase1"
src="$PWD/experiments/phase1/dual"
mkdir -p "$base/dual/src"
cp "$src/Cargo.toml.in" "$base/dual/Cargo.toml"
cp "$src/mesh.rs" "$base/dual/src/"
cd "$base/dual"
python3 - <<'PY'
from pathlib import Path
src = Path('../ovpn/omnitun/crates/vpn-openvpn/examples/openvpn-interop.rs').read_text()
call = 'let (sent, answered) = ping(&tun_tx, &mut tun_rx, settings.address, target, seconds).await?;'
assert src.count(call) == 1 and src.count('let mut engine =') == 1
src = src.replace('let mut engine =', 'let mesh = start_mesh().await?;\n    let mut engine =')
src = src.replace(call, '''let (packets, mesh_result) = tokio::join!(
        ping(&tun_tx, &mut tun_rx, settings.address, target, seconds),
        check_mesh(&mesh)
    );
    let (sent, answered) = packets?;
    mesh.shutdown(Some(Duration::from_secs(2))).await;
    mesh_result?;''')
Path('src/main.rs').write_text(src + '\ninclude!("mesh.rs");\n')
PY
export CARGO_TARGET_DIR="$base/mesh/source/target"
cp "$src/Cargo.lock" .
cargo build --locked
