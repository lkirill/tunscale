#!/bin/bash
# Verify the release bundle without installing or starting the system service.
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/build-app.sh
scripts/check-daemon-service.sh
TUNSCALE_TEST_HELPER="$PWD/build/Tunscale.app/Contents/Helpers/tunscaled" scripts/swift-test.sh
"$(swift build -c release --show-bin-path)/tunscale-render" panels build/panels
if [[ ${1:-} == --testbed ]]; then
    scripts/check-tunscaled.sh
    scripts/check-magic-dns.sh
fi
