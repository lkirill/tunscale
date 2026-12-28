#!/bin/bash
# Builds a self-contained openvpn (only system libraries are linked dynamically) into build/stock.
# Needs the Command Line Tools and: brew install openssl@4 lzo lz4
#   OPENVPN_OUT=<file>   write it elsewhere
set -euo pipefail
cd "$(dirname "$0")/.."
version=2.7.10
sha256=0584613ade97a5ab67bf3e7b99feaaf6a70d50f8a2600a66cc32ed2458d64d63
repo=$PWD; out=${OPENVPN_OUT:-$repo/build/stock/openvpn}
case "$out" in /*) ;; *) out=$repo/$out ;; esac
mkdir -p build third_party "$(dirname "$out")"
brew=$(brew --prefix)
ssl=$brew/opt/openssl@4
for lib in "$ssl/lib/libssl.a" "$brew/opt/lzo/lib/liblzo2.a" "$brew/opt/lz4/lib/liblz4.a"; do
  [ -f "$lib" ] || { echo "missing $lib. Run: brew install openssl@4 lzo lz4" >&2; exit 1; }
done
tar=third_party/openvpn-$version.tar.gz
[ -f "$tar" ] || { curl -sfL -o "$tar.part" "https://swupdate.openvpn.net/community/releases/openvpn-$version.tar.gz" && mv "$tar.part" "$tar"; }
echo "$sha256  $tar" | shasum -a 256 -c - >/dev/null || { echo "$tar has the wrong checksum" >&2; exit 1; }
[ -d "third_party/openvpn-$version" ] || tar xzf "$tar" -C third_party
# The linker prefers a dylib next to a static library, so it gets a folder with static ones only.
static=$repo/third_party/openvpn-static
mkdir -p "$static"
ln -sf "$ssl/lib/libssl.a" "$ssl/lib/libcrypto.a" "$brew/opt/lzo/lib/liblzo2.a" "$brew/opt/lz4/lib/liblz4.a" "$static/"
export GIT_CEILING_DIRECTORIES=$repo/third_party   # or configure reports our own git commit
cd "third_party/openvpn-$version"
{
  [ -f Makefile ] || ./configure --disable-dependency-tracking --with-crypto-library=openssl --disable-plugins \
    OPENSSL_CFLAGS="-I$ssl/include" OPENSSL_LIBS="-L$static -lssl -lcrypto" \
    LZO_CFLAGS="-I$brew/opt/lzo/include" LZO_LIBS="-L$static -llzo2" \
    LZ4_CFLAGS="-I$brew/opt/lz4/include" LZ4_LIBS="-L$static -llz4"
  make -j8
} >"$repo/build/openvpn-build.log" 2>&1 || { tail -15 "$repo/build/openvpn-build.log" >&2; exit 1; }
install -m 755 src/openvpn/openvpn "$out.new"; mv -f "$out.new" "$out"
if otool -L "$out" | tail -n +2 | grep -v -E '^\s+(/usr/lib|/System)/'; then echo "openvpn depends on libraries outside macOS" >&2; exit 1; fi
"$out" --version | head -1
