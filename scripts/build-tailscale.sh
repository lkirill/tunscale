#!/bin/bash
# Builds tailscale and tailscaled into build/stock.
#   TAILSCALE_SRC=<dir>   build your own checkout instead of the pinned release
#   TAILSCALE_REF=<tag>   another release tag for the default checkout
#   --with-headscale      also build the headscale used by the test bench
set -euo pipefail
cd "$(dirname "$0")/.."
repo=$PWD; mkdir -p build/stock third_party
export GOTOOLCHAIN=auto

fetch() { # url tag dir
  [ -d "$3" ] || git -c advice.detachedHead=false clone -q --depth 1 -b "$2" "$1" "$3"
}
src=${TAILSCALE_SRC:-}
if [ -z "$src" ]; then
  ref=${TAILSCALE_REF:-v1.106.7}
  if [ "$ref" = v1.106.7 ]; then src=third_party/tailscale; else src=third_party/tailscale-$ref; fi
  fetch https://github.com/tailscale/tailscale "$ref" "$src"
fi
if [ "${1:-}" = --with-headscale ]; then
  fetch https://github.com/juanfont/headscale v0.29.9 third_party/headscale
  (cd third_party/headscale && go build -p 4 -o "$repo/build/stock/headscale" ./cmd/headscale) & hs=$!
fi
cd "$src"
eval "$(./build_dist.sh shellvars)"
go build -p 5 -ldflags "-X tailscale.com/version.longStamp=$VERSION_LONG -X tailscale.com/version.shortStamp=$VERSION_SHORT" \
  -o "$repo/build/stock/" ./cmd/tailscale ./cmd/tailscaled
[ -z "${hs:-}" ] || wait "$hs"
"$repo/build/stock/tailscaled" --version | head -1
