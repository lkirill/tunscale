#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
test "$EUID" -ne 0
for exe in openvpn headscale tailscale tailscaled; do
    test -x "build/stock/$exe" || { echo "Missing build/stock/$exe" >&2; exit 1; }
done
unset PHASE1_OPENVPN_CLIENT
lab=experiments/phase1
python3 -B "$lab/bench.py" python3 -B "$lab/mesh/smoke.py"
python3 -B "$lab/ovpn/smoke.py" --matrix
python3 -B "$lab/bench.py" python3 -B "$lab/dual/run.py"
