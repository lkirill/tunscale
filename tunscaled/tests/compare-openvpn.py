#!/usr/bin/env python3
"""Compare local OpenVPN clients on loopback. Never create a system TUN or apply routes."""
from pathlib import Path
import os
import socket
import struct
import subprocess as sp
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
TB = Path('/Applications/Tunnelblick.app/Contents/Resources/openvpn/default')
STOCK = ROOT / 'build/stock/openvpn'


def checksum(data):
    total = sum(v for v, in struct.iter_unpack('!H', data + bytes(len(data) % 2)))
    while total > 65535:
        total = (total & 65535) + (total >> 16)
    return struct.pack('!H', total ^ 65535)


def virtual_client():
    tun = socket.socket(fileno=int(os.environ['TUNTAP_SOCKET_FD']))
    tun.settimeout(.75)
    src = socket.inet_aton('10.99.0.10')
    dst = socket.inet_aton('10.42.64.1')
    for seq in range(63):
        start = time.monotonic()
        if seq == 6:
            Path('pause-echo').touch()
        elif seq == 57:
            Path('pause-echo').unlink()
        echo = struct.pack('!BBHHH', 8, 0, 0, 33, seq) + b'omnitun interop'
        packet = struct.pack('!BBHHHBBH', 69, 0, len(echo) + 20, seq, 0, 64, 1, 0) + src + dst
        packet = packet[:10] + checksum(packet) + packet[12:]
        tun.send(packet + echo[:2] + checksum(echo) + echo[4:])
        try:
            response = tun.recv(2048)
            ok = response[12:20] == dst + src and response[20] == 0 and response[24:] == echo[4:]
        except socket.timeout:
            ok = False
        with Path('results').open('a') as log:
            log.write('1' if ok else '0')
        time.sleep(max(0, 1 - (time.monotonic() - start)))


def run_client():
    import tomllib
    null = os.environ.get('COMPARE_TUNNELBLICK') == '1'
    binary = TB if null else STOCK
    port = tomllib.loads(Path('profile.toml').read_text())['profile'][0]['remotes'][0]['port']
    auth = Path('lab-login')
    auth.write_text('tester\n012345\n')
    device = ['--dev', 'null'] if null else [
        '--dev', 'tun', '--dev-node', 'unix:' + str(Path(__file__).resolve()), '--script-security', '2']
    args = [binary, '--client', '--proto', 'udp', '--remote', '127.0.0.1', str(port),
            '--nobind', '--route-noexec', '--ifconfig-noexec', '--remote-cert-tls', 'server',
            '--verify-x509-name', 'vpn.server', 'name', '--ca', 'ca.crt', '--cert', 'client.crt',
            '--key', 'client.key', '--auth-user-pass', str(auth), '--auth-nocache',
            '--verb', '4', '--status', 'counts', '1', *device]
    logfile = Path('client.log')
    with logfile.open('w') as stream:
        client = sp.Popen(args, stdout=stream, stderr=sp.STDOUT)
    try:
        start = time.monotonic()
        until = start + (45 if null else 72)
        while time.monotonic() < until:
            if time.monotonic() - start > 10 and 'Initialization Sequence Completed' not in logfile.read_text():
                raise RuntimeError('Test setup failed')
            if client.poll() is not None:
                raise RuntimeError('Test client stopped')
            if not null and Path('results').exists() and len(Path('results').read_text()) == 63:
                break
            time.sleep(.5)
        log = logfile.read_text()
        assert log.count('Initialization Sequence Completed') == 1
        assert 'SIGUSR1' not in log and 'ping-restart 30' in log
        if null:
            counts = dict(row.split(',', 1) for row in Path('counts').read_text().splitlines() if ',' in row)
            assert counts['TUN/TAP read bytes'] == counts['TUN/TAP write bytes'] == '0'
            assert int(counts['Auth read bytes']) > 0
            print('PASS: Tunnelblick engine, null interface, 45s without user data, no restart', flush=True)
        else:
            result = Path('results').read_text()
            assert result[:6].count('1') >= 4 and result[6:57] == '0' * 51 and result[57:].count('1') >= 5, result
            print('PASS: stock OpenVPN, 51s without replies, no restart, replies resumed', flush=True)
    finally:
        if client.poll() is None:
            client.terminate()
            client.wait(timeout=6)


if __name__ == '__main__':
    if 'TUNTAP_SOCKET_FD' in os.environ:
        virtual_client()
    elif len(sys.argv) > 1:
        run_client()
    else:
        sys.path.insert(0, str(ROOT / 'experiments/phase1'))
        from ovpn import smoke
        smoke.CLIENT = Path(__file__).resolve()
        with tempfile.TemporaryDirectory(prefix='td-compare-', dir='/tmp') as tmp:
            work = Path(tmp)
            smoke.setup(work)
            smoke.run(work, 'udp', 'otp', 85)
