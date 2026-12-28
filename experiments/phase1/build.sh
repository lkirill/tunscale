#!/bin/bash
# Keep the entire Rust toolchain under build/. No changes to the shell profile.
set -euo pipefail
cd "$(dirname "$0")/../.."
[[ "$(uname -sm)" == "Darwin arm64" && "$EUID" -ne 0 ]] || exit 1
mkdir -p build/phase1
cat > build/phase1/env.sh <<'ENV'
export RUSTUP_HOME="$PWD/build/phase1/rustup"
export CARGO_HOME="$PWD/build/phase1/cargo"
export PATH="$CARGO_HOME/bin:$PATH"
export CARGO_PROFILE_DEV_DEBUG=0
export CARGO_BUILD_JOBS=5
ENV
source build/phase1/env.sh
if [[ ! -x "$CARGO_HOME/bin/rustc" ]]; then
    (
        cd build/phase1
        curl -fsSL --retry 2 -o rustup-init https://static.rust-lang.org/rustup/archive/1.29.4/aarch64-apple-darwin/rustup-init
        echo '217d1f3386b158fa54c14e234bf59b060abfb955d511e2603e94ace0467796f8  rustup-init' | shasum -a 256 -c -
        chmod +x rustup-init
        ./rustup-init -y --profile minimal --no-modify-path --default-toolchain 1.101.0
    )
fi
rustc -V
for component in mesh ovpn dual; do
    "experiments/phase1/$component/build.sh"
done
