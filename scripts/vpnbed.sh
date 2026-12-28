#!/bin/bash
# Temporary certificates for the loopback OpenVPN fixture.
set -euo pipefail
if [ "$1" = certs ]; then
  mkdir -p "$2"; cd "$2"
  openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 2 -subj /CN=testca 2>/dev/null
  for n in server client; do
    openssl req -newkey rsa:2048 -nodes -keyout $n.key -out $n.csr -subj /CN=vpn.$n 2>/dev/null
    echo "extendedKeyUsage=${n}Auth" >$n.ext
    echo "keyUsage=critical,digitalSignature,keyEncipherment" >>$n.ext
    openssl x509 -req -in $n.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out $n.crt -days 2 -extfile $n.ext 2>/dev/null
  done
  exit
fi
exit 1
