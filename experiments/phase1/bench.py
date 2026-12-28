"""Run COMMAND URL KEYFILE against a short-lived, loopback-only Headscale."""
import json
import os
from pathlib import Path
import socket
import subprocess as sp
import sys
import tempfile
import time
from contextlib import ExitStack

ROOT = Path(__file__).resolve().parents[2]
BIN = ROOT / 'build/stock'


def ports():
    with ExitStack() as stack:
        result = []
        for kind in (socket.SOCK_STREAM,) * 3 + (socket.SOCK_DGRAM,):
            s = stack.enter_context(socket.socket(socket.AF_INET, kind))
            s.bind(('127.0.0.1', 0))
            result.append(s.getsockname()[1])
        return result


def stop(proc):
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except sp.TimeoutExpired:
            proc.kill()
            proc.wait()


def run(work, command):
    port, metrics, grpc, stun = ports()
    url = f'http://127.0.0.1:{port}'
    config = work / 'config.yaml'
    config.write_text(f"""server_url: {url}
listen_addr: 127.0.0.1:{port}
metrics_listen_addr: 127.0.0.1:{metrics}
grpc_listen_addr: 127.0.0.1:{grpc}
noise: {{ private_key_path: {work}/noise.key }}
prefixes: {{ v4: 100.64.0.0/10, v6: "fd7a:115c:a1e0::/48", allocation: sequential }}
derp:
  server:
    enabled: true
    region_id: 999
    region_code: test
    region_name: Test
    verify_clients: false
    stun_listen_addr: 127.0.0.1:{stun}
    private_key_path: {work}/derp.key
    automatically_add_embedded_derp_region: false
    ipv4: 127.0.0.1
  urls: []
  paths: [{work}/map.yaml]
  auto_update_enabled: false
disable_check_updates: true
database: {{ type: sqlite, sqlite: {{ path: {work}/db.sqlite }} }}
log: {{ level: warn }}
policy: {{ mode: file, path: "" }}
dns: {{ magic_dns: true, base_domain: test.internal, override_local_dns: false, nameservers: {{ global: [] }} }}
unix_socket: {work}/hs.sock
unix_socket_permission: "0700"
logtail: {{ enabled: false }}
""")
    hs = [BIN / 'headscale', '-c', config]
    def call(*args):
        return sp.check_output([*hs, *args, '-o', 'json'], timeout=10)
    with (work / 'hs.log').open('w') as log, ExitStack() as stack:
        relay = sp.Popen([sys.executable, Path(__file__).resolve().with_name('relay.py'),
                          str(port), str(stun)], cwd=work)
        stack.callback(stop, relay)
        for _ in range(100):
            if relay.poll() is not None:
                raise RuntimeError('TLS relay exited')
            if (work/'map.yaml').exists():
                break
            time.sleep(.1)
        else:
            raise TimeoutError('TLS relay startup')
        proc = sp.Popen([*hs, 'serve'], stdout=log, stderr=sp.STDOUT)
        try:
            for _ in range(150):
                if proc.poll() is not None:
                    raise RuntimeError((work / 'hs.log').read_text()[-800:])
                if (work / 'hs.sock').exists():
                    break
                time.sleep(.1)
            call('users', 'create', 'tester')
            key = work / 'key'
            key.write_text(json.loads(call('preauthkeys', 'create', '-u', '1', '--reusable'))['key'])
            print('Headscale ready on loopback', flush=True)
            result = sp.run([*command, url, key])
            nodes = json.loads(call('nodes', 'list')) or []
            print('Headscale registered nodes:', len(nodes), flush=True)
            return result.returncode
        finally:
            stop(proc)


if __name__ == '__main__':
    if len(sys.argv) < 2:
        sys.exit('Usage: bench.py COMMAND [ARG…] (URL and KEYFILE appended)')
    os.umask(0o077)
    for var in list(os.environ):
        if var.lower() in ('http_proxy', 'https_proxy', 'all_proxy') or var.startswith('HEADSCALE_'):
            del os.environ[var]
    with tempfile.TemporaryDirectory(prefix='ts1-', dir='/tmp') as tmp:
        sys.exit(run(Path(tmp), sys.argv[1:]))
