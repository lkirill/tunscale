"""Isolated Rust client vs stock OpenVPN on loopback with an in-memory TUN."""
import argparse
import hashlib
import os
from pathlib import Path
import socket
import ssl
import subprocess as sp
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
OMNITUN = ROOT / 'build/phase1/ovpn/omnitun'
CLIENT = Path(os.environ.get('PHASE1_OPENVPN_CLIENT', OMNITUN / 'target/debug/examples/openvpn-interop'))
SERVER = ROOT / 'build/stock/openvpn'


def setup(work):
    sp.run([ROOT / 'scripts/vpnbed.sh', 'certs', work], check=True)
    der = ssl.PEM_cert_to_DER_cert((work / 'client.crt').read_text())
    (work / 'client.sha256').write_text(hashlib.sha256(der).hexdigest())
    sp.run(['openssl', 'pkcs8', '-topk8', '-nocrypt', '-in', 'client.key',
            '-outform', 'der', '-out', 'client.p8'], cwd=work, check=True)
    sp.run([SERVER, '--genkey', 'tls-crypt', 'tc.key'], cwd=work, check=True)
    auth = work / 'auth.sh'
    auth.write_text('''#!/bin/sh
set -eu
{ IFS= read -r user; IFS= read -r response; } < "$1"
[ "$user" = tester ] || exit 1
case "$(cat mode):$response" in
    password:pass|otp:012345|soak:012345|static:SCRV1:cGFzcw==:MTIzNDU2|dynamic:CRV1::teststate::123456) exit 0 ;;
    dynamic:pass) echo 'CRV1:R,E:teststate:dGVzdGVy:Code' > "$auth_failed_reason_file" ;;
esac
exit 1
''')
    auth.chmod(0o700)


def run(work, transport, mode, duration):
    with socket.socket(type=socket.SOCK_DGRAM if transport == 'udp' else socket.SOCK_STREAM) as s:
        s.bind(('127.0.0.1', 0))
        port = s.getsockname()[1]
    (work / 'mode').write_text(mode)
    wrapped = mode in ('static', 'dynamic', 'cert')
    lab_server = mode == 'soak' and os.environ.get('COMPARE_SERVER') == 'tb-3021'
    dev = '' if lab_server else f'dev-node "unix:{HERE}/echo.py"'
    renewal = 'auth-gen-token 3600 600\nreneg-sec 30 30' if mode == 'soak' else ''
    if mode == 'soak' and os.environ.get('TUNSCALE_CLIENT_RENEWAL') == '1':
        renewal = 'auth-gen-token 3600 600'
    if mode == 'soak' and os.environ.get('TUNSCALE_LONG_COMPARE') == '1':
        renewal = 'auth-gen-token 14400 600\nreneg-sec 3600 3600'
        if os.environ.get('TUNSCALE_REFRESH_COMPARE') == '1':
            renewal = 'auth-gen-token 3600 120\nreneg-sec 270 270'
        if os.environ.get('TUNSCALE_FAST_COMPARE') == '1':
            renewal = 'hand-window 5\nauth-gen-token 3600 12\nreneg-sec 30 30'
    domain_push = '' if mode == 'cert' else 'push "dhcp-option DOMAIN lab.test"'
    auth_check = '' if mode == 'cert' else f'auth-user-pass-verify "{work}/auth.sh" via-file'
    (work / 'server.conf').write_text(f'''mode server
tls-server
local 127.0.0.1
port {port}
proto {"udp4" if transport == "udp" else "tcp4-server"}
dev tun
{dev}
ifconfig-noexec
route-noexec
topology subnet
ifconfig 10.99.0.1 255.255.255.0
ifconfig-pool 10.99.0.10 10.99.0.20
push "topology subnet"
push "route-gateway 10.99.0.1"
push "route 10.42.64.0 255.255.192.0"
push "dhcp-option DNS 10.99.0.1"
{domain_push}
keepalive 5 30
{renewal}
ca ca.crt
cert server.crt
key server.key
data-ciphers AES-256-GCM
{"tls-crypt tc.key" if wrapped else ""}
dh none
script-security 2
{auth_check}
tmp-dir "{work}"
verb {6 if os.environ.get('TUNSCALE_TEST_TIMING') == '1' else 3}
''')
    otp = 'static_challenge = { text = "Code", echo = false }' if mode == 'static' else ''
    control = '''control_channel = "tls-crypt"
static_key = """@pki:tc.key@"""''' if wrapped else ''
    (work / 'profile.toml').write_text(f'''[[profile]]
name = "lab"
protocol = "openvpn"
remotes = [{{ host = "127.0.0.1", port = {port}, transport = "{transport}" }}]
ca_pem = """@pki:ca.crt@"""
client_certificate = "@pki:client.sha256@"
client_chain_pem = """@pki:client.crt@"""
verify_x509_name = {{ name = "vpn.server", kind = "name" }}
{control}
auth_user_pass = true
username = "tester"
{otp}
''')
    log = work / 'server.log'
    echo = None
    with log.open('w') as stream:
        if lab_server:
            binary = ROOT / 'build/phase2/analysis/tb-3021/src/openvpn/openvpn'
            host, tun = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
            with host, tun:
                server = sp.Popen([binary, '--config', 'server.conf'], cwd=work,
                                  stdout=stream, stderr=sp.STDOUT, pass_fds=(tun.fileno(),),
                                  env=dict(PATH='/usr/bin:/bin', TUNSCALE_TEST_FD=str(tun.fileno())))
                try:
                    echo = sp.Popen([sys.executable, HERE / 'echo.py'], cwd=work,
                                    pass_fds=(host.fileno(),), env=dict(TUNSCALE_TEST_UTUN='1',
                                    TUNTAP_SOCKET_FD=str(host.fileno())))
                except Exception:
                    server.terminate()
                    server.wait(timeout=5)
                    raise
        else:
            server = sp.Popen([SERVER, '--config', 'server.conf'], cwd=work, stdout=stream, stderr=sp.STDOUT)
    try:
        for _ in range(100):
            if server.poll() is not None:
                raise RuntimeError('OpenVPN server exited')
            if 'Initialization Sequence Completed' in log.read_text():
                break
            time.sleep(.05)
        else:
            raise TimeoutError('OpenVPN server did not start')
        print(f'Running OpenVPN {transport} + mutual TLS + AES-256-GCM + {mode}'
              + (' + tls-crypt' if wrapped else ''), flush=True)
        env = dict(os.environ, INTEROP_PKI=str(work), INTEROP_USERNAME='tester',
                   INTEROP_PASSWORD='012345' if mode == 'otp' else 'pass', INTEROP_OTP='123456',
                   INTEROP_DURATION=str(duration), RUST_LOG='warn',
                   INTEROP_EXPECT='route=10.42.64.0/18,dns=10.99.0.1,domain=lab.test')
        sp.run([CLIENT, 'profile.toml', 'lab', '10.42.64.1'], cwd=work,
               env=env, timeout=40 + duration, check=True)
    except Exception:
        print("Test server exit status:",server.poll(),flush=True)
        if os.environ.get('TUNSCALE_TEST_TIMING') == '1':
            import re
            from collections import Counter
            counts = Counter()
            for line in log.read_text().splitlines():
                match = re.search(r'(READ|WRITE) \[(\d+)\].*?: (P_\w+)', line)
                if match:
                    counts[(line[11:19], match[1], match[3])] += 1
            for k, n in list(counts.items())[-90:]:
                print(*k,n)
            raise
        # Server logs may include credential-bearing PUSH_REPLY messages.
        for line in log.read_text().splitlines()[-20:]:
            if not any(item in line.lower() for item in ('auth-token', 'push_reply', 'password')):
                print(line, file=sys.stderr)
        raise
    finally:
        if echo is not None:
            echo.terminate()
            echo.wait(timeout=5)
        if server.poll() is None:
            server.terminate()
            try:
                server.wait(timeout=5)
            except sp.TimeoutExpired:
                server.kill()
                server.wait()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--matrix', action='store_true', help='test UDP and TCP with password and three OTP flows')
    parser.add_argument('--duration', type=int, default=2, help='seconds of echo traffic per case')
    args = parser.parse_args()
    if not 1 <= args.duration <= 600 or os.geteuid() == 0:
        parser.error('run unprivileged with a duration of 1–600 seconds')
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='ovpn1-', dir='/tmp') as tmp:
        setup(Path(tmp))
        for proto in (['udp', 'tcp'] if args.matrix else ['udp']):
            for flow in (['password', 'otp', 'static', 'dynamic'] if args.matrix else ['otp']):
                run(Path(tmp), proto, flow, args.duration)
