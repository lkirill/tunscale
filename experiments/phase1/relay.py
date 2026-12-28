"""Supply TLS for the embedded Headscale DERP on loopback with an ephemeral pinned cert."""
import asyncio
import hashlib
import os
from pathlib import Path
import ssl
import subprocess as sp
import sys


async def pipe(src, dst):
    try:
        while data := await src.read(65536):
            dst.write(data)
            await dst.drain()
    except ConnectionError:
        pass
    finally:
        dst.close()


async def run(work, port, stun):
    strict = os.environ.get('TUNSCALE_STRICT_DERP') == '1'
    hostname = 'localhost' if strict else '127.0.0.1'

    async def forward(reader, writer):
        headers = b''
        if strict:
            headers = await reader.readuntil(b'\r\n\r\n')
            host = f'host: {hostname}:{writer.get_extra_info("sockname")[1]}'.encode()
            if not headers.startswith(b'GET /derp HTTP/1.1\r\n') or host not in headers.lower().splitlines():
                writer.write(b'HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n')
                await writer.drain()
                writer.close()
                return
        r, w = await asyncio.open_connection('127.0.0.1', port)
        w.write(headers)
        await asyncio.gather(pipe(reader, w), pipe(r, writer))

    (work/'tls.cnf').write_text("""[req]
distinguished_name = dn
x509_extensions = san
[dn]
[san]
subjectAltName = DNS:localhost, IP:127.0.0.1
""")
    sp.run(['openssl', 'req', '-config', 'tls.cnf', '-x509', '-newkey', 'rsa:2048', '-nodes',
            '-keyout', 'tls.key', '-out', 'tls.crt', '-days', '1', '-subj', '/CN=localhost'],
           cwd=work, stderr=sp.DEVNULL, check=True)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(work/'tls.crt', work/'tls.key')
    der = ssl.PEM_cert_to_DER_cert((work/'tls.crt').read_text())
    server = await asyncio.start_server(forward, '127.0.0.1', 0, ssl=ctx)
    (work/'map.tmp').write_text(f"""regions:
  999:
    regionid: 999
    regioncode: lab
    regionname: Lab
    nodes:
      - name: 999a
        regionid: 999
        hostname: {hostname}
        ipv4: 127.0.0.1
        ipv6: none
        stunport: {stun}
        derpport: {server.sockets[0].getsockname()[1]}
        certname: "sha256-raw:{hashlib.sha256(der).hexdigest()}"
""")
    (work/'map.tmp').rename(work/'map.yaml')
    await server.serve_forever()


if __name__ == '__main__':
    asyncio.run(run(Path.cwd(), int(sys.argv[1]), int(sys.argv[2])))
