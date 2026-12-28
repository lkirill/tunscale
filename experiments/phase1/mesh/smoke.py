"""Join two userspace-only Rust nodes on a disposable, local Headscale."""
import ipaddress
import json
import os
from pathlib import Path
import re
import subprocess as sp
import sys
import socketserver
import threading
import time
from contextlib import ExitStack
from tempfile import TemporaryDirectory

BIN = Path(__file__).resolve().parents[3] / 'build/phase1/mesh/source/target/debug'


def stop(proc):
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except sp.TimeoutExpired:
            proc.kill()
            proc.wait()


def wait_for(check, reason):
    for _ in range(100):
        if check():
            return
        time.sleep(0.1)
    raise RuntimeError(reason)


class Node:
    def __init__(self, stack, work, name, url, key):
        self.socket = work / (name + '.sock')
        self.name = name
        env = dict(PATH='/usr/bin:/bin', HOME=str(work), TS_CONTROL_URL=url,
                   TS_RS_EXPERIMENT='this_is_unstable_software', TS_DISABLE_PORTMAPPER='1')
        p = sp.Popen([BIN / 'tailnetd', '--statedir', work / name, '--socket', self.socket,
                      '--tun=userspace-networking'], env=env, stdout=sp.DEVNULL)
        stack.callback(stop, p)
        wait_for(lambda: p.poll() is not None or self.socket.is_socket(), 'no LocalAPI socket')
        if p.poll() is not None:
            raise RuntimeError(f'tailnetd exited ({p.returncode})')
        self.cli('up', '--control-url', url, '--hostname', name, '--authkey', f'file:{key}',
                 '--timeout', '20s')
        wait_for(self.running, 'no userspace IPv4 address')
        print(name, self.ip, 'Running, TUN=false', flush=True)

    def cli(self, *args):
        return sp.check_output([BIN / 'tnet', '--socket', self.socket, *args],
                               timeout=25, text=True, env={'PATH': '/usr/bin:/bin'})

    def status(self):
        return json.loads(self.cli('status', '--json'))

    def running(self):
        s = self.status()
        if s['TUN'] is not False or s['BackendState'] != 'Running':
            return False
        for ip in s['TailscaleIPs']:
            if ipaddress.ip_address(ip) in ipaddress.ip_network('100.64.0.0/10'):
                self.ip = ip
                return True
        return False

    def sees(self, other):
        return any(other.ip in p['TailscaleIPs'] for p in self.status()['Peer'].values())

    def ping(self, other):
        reply = self.cli('ping', '--tsmp', '-c', '8', '--timeout', '2s', other.ip)
        if 'pong from' not in reply:
            raise RuntimeError('No TSMP reply')
        print(self.name, 'TSMP OK', flush=True)

    def transfer(self, other):
        host = f'{other.name}.test.internal'
        data = sp.check_output([BIN / 'tnet', '--socket', self.socket, 'nc', host, '8443'],
                               timeout=15, input=b'test-payload\n')
        if data != b'reply:test-payload\n':
            raise RuntimeError(f'No TCP reply from {host}')
        print(f'{self.name} to {host} TCP echo OK', flush=True)


class Echo(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(4)
        while line := self.rfile.readline(64):
            self.wfile.write(b'reply:' + line)


def main(command, url, key):
    if not re.fullmatch(r'http://127\.0\.0\.1:[0-9]+', url) or os.geteuid() == 0:
        sys.exit('Only local Headscale and unprivileged runs are supported.')
    with TemporaryDirectory(prefix='mesh-', dir='/tmp') as tmp, ExitStack() as stack:
        a, b = [Node(stack, Path(tmp), name, url, key) for name in ('mesh-a', 'mesh-b')]
        if a.ip == b.ip:
            raise RuntimeError('duplicate node IPs')
        wait_for(lambda: a.sees(b) and b.sees(a), 'missing peers in network map')
        print('Both network maps contain the other peer', flush=True)
        server = stack.enter_context(socketserver.ThreadingTCPServer(('127.0.0.1', 0), Echo))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        stack.callback(server.shutdown)
        b.cli('serve', 'tcp', '8443', str(server.server_address[1]))
        a.ping(b)
        a.transfer(b)
        if command:
            env = dict(os.environ, PHASE1_URL=url, PHASE1_KEYFILE=str(Path(key).resolve()),
                       MESH_TNET=str(BIN / 'tnet'),
                       MESH_SOCKET=str(a.socket), MESH_PEER_IP=b.ip)
            sp.run(command, env=env, check=True)
        b.ping(a)
        for node in (b, a):
            node.cli('down')
            wait_for(lambda: node.status()['BackendState'] == 'Stopped', 'down failed')
        print('Both mesh nodes stopped', flush=True)


if __name__ == '__main__':
    args = sys.argv[1:]
    if len(args) < 2 or (len(args) > 2 and args[0] != '--'):
        sys.exit('Usage: smoke.py [-- COMMAND …] URL KEYFILE')
    main(args[1:-2], *args[-2:])
