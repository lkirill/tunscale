#!/bin/sh
# Command Line Tools ship Swift Testing, but the compiler has to be told where its macros are.
set -eu
cd "$(dirname "$0")/.."
plugins="$(xcode-select -p)/usr/lib/swift/host/plugins/testing"
if [ -d "$plugins" ]; then set -- -Xswiftc -plugin-path -Xswiftc "$plugins" "$@"; fi
exec swift test "$@"
