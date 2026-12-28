"""Start the stock userspace peer for the combined Rust client."""
from pathlib import Path
import os
import re
import subprocess as sp
import sys
import time
import socketserver
import threading

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
sys.path.insert(0, str(HERE.parent))
from bench import BIN, stop

class Echo(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(4)
        while line := self.rfile.readline(64):
            self.wfile.write(b'reply:' + line)


url, key = sys.argv[1:]
if not re.fullmatch(r'http://127\.0\.0\.1:[0-9]+', url) or os.geteuid() == 0:
    sys.exit('Only local unprivileged bench runs supported')
work = Path(key).parent
sock = work / 'stock.sock'
env = dict(PATH='/usr/bin:/bin', HOME=str(work), TS_DISABLE_PORTMAPPER='1',
           TS_NO_LOGS_NO_SUPPORT='true')
with (work / 'peer.log').open('w') as log:
    peer = sp.Popen([BIN / 'tailscaled', '--tun=userspace-networking', f'--socket={sock}',
                     f'--statedir={work}/stock', '--port=0', '--no-logs-no-support'],
                    stdout=log, stderr=sp.STDOUT, env=env)
    try:
        for _ in range(100):
            if sock.is_socket():
                break
            time.sleep(.1)
        cli = [BIN / 'tailscale', '--socket', sock]
        sp.run([*cli, 'up', '--login-server', url, '--auth-key', f'file:{key}',
                '--hostname', 'go-peer', '--timeout', '15s'], env=env, timeout=20, check=True)
        ip = sp.check_output([*cli, 'ip', '-4'], text=True, env=env, timeout=5).strip()
        print('Stock Go peer', ip, flush=True)
        test_env = dict(os.environ, PHASE1_URL=url, PHASE1_KEYFILE=key, MESH_PEER_IP=ip,
                        TS_RS_EXPERIMENT='this_is_unstable_software',
                        PHASE1_OPENVPN_CLIENT=str(ROOT/'build/phase1/mesh/source/target/debug/dual-probe'))
        with socketserver.ThreadingTCPServer(('127.0.0.1', 0), Echo) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            target = f'tcp://127.0.0.1:{server.server_address[1]}'
            sp.run([*cli, 'serve', '--bg', '--tcp=8443', target],
                   timeout=10, check=True, env=env)
            sys.exit(sp.run([sys.executable, HERE.parent/'ovpn/smoke.py', '--duration', '20'],
                            env=test_env).returncode)
    finally:
        stop(peer)
