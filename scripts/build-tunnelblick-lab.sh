#!/bin/bash
# Apple Silicon only. Use the official Tunnelblick v8.0.3 source archive.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/phase2/analysis
cd build/phase2/analysis
echo '4199412d489b77dcd1b498c8d7529716ba331d82cd27f7b10471e3af00b5d817  tb-803.tgz' | shasum -a 256 -c -
test ! -e tb-3021 || { echo "Existing lab build left intact"; exit 1; }
stage=$(mktemp -d "$PWD/tb-build.XXXXXX")
cd "$stage"
tar xzf ../tb-803.tgz Tunnelblick-8.0.3/third_party/sources/{openssl-3.0.21.tar.gz,openvpn/openvpn-2.6.21}
tar xzf Tunnelblick-8.0.3/third_party/sources/openssl-3.0.21.tar.gz
(
    cd openssl-3.0.21
    ./Configure darwin64-arm64-cc no-shared no-tests --prefix="$PWD/dest"
    make -j4 build_sw
) >sslbuild.log 2>&1
d="$PWD/Tunnelblick-8.0.3/third_party/sources/openvpn/openvpn-2.6.21"
mkdir -p tb-lab
tar xzf "$d/openvpn-2.6.21.tar.gz" -C tb-lab --strip-components=1
cd tb-lab
for item in "$d"/patches/*.diff; do patch -p1 -s < "$item"; done
python3 - <<'PY'
from pathlib import Path
p=Path("src/openvpn/tun.c")
s=p.read_text()
a=s.index('#ifdef HAVE_NET_IF_UTUN_H\n    /* If dev_node does not start')
b=s.index('\n}\n\nvoid\nclose_tun(',a)
s=s[:a]+'''    /* Local tests only. Never open or configure an actual interface. */
    const char *fd = getenv("TUNSCALE_TEST_FD");
    ASSERT(fd && atoi(fd) > 2);
    tt->fd = dup(atoi(fd));
    ASSERT(tt->fd >= 0);
    set_nonblock(tt->fd);
    tt->actual_name = string_alloc("lab", NULL);
    tt->is_utun = true;
'''+s[b:]
p.write_text(s)
PY
brew=/opt/homebrew/opt
export CPPFLAGS="-I$PWD/../openssl-3.0.21/include -I$brew/lzo/include -I$brew/lz4/include"
export LDFLAGS="-L$PWD/../openssl-3.0.21 -L$brew/lzo/lib -L$brew/lz4/lib"
./configure --disable-debug --disable-plugin-auth-pam --disable-dependency-tracking --disable-dco --disable-unit-tests > ../configure-3021.log 2>&1 || { tail -10 ../configure-3021.log; exit 1; }
make -j4 >../make-3021.log 2>&1 || { tail -15 ../make-3021.log; exit 1; }
src/openvpn/openvpn --version | sed -n '1,3p'
cd ..
mv tb-lab ../tb-3021
