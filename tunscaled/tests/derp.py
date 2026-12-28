"""Require a successful handshake with stock Go over the local DERP proxy alone."""
from contextlib import ExitStack
from pathlib import Path
import json
import os
import socket
import subprocess as sp
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'experiments/phase1'))
from bench import BIN, stop

binary, url, key = sys.argv[1:]
assert os.geteuid() and url.startswith('http://127.0.0.1:')
assert os.environ.get('TUNSCALE_STRICT_DERP') == '1'
work = Path(key).parent
sock = work / 'stock.sock'
state = work / 'rust'
state.mkdir(mode=0o700)
env = dict(PATH='/usr/bin:/bin', HOME=str(work), TS_DISABLE_PORTMAPPER='1',
           TS_NO_LOGS_NO_SUPPORT='true', TS_DEBUG_ALWAYS_USE_DERP='true')


def ready(path, proc):
    for _ in range(100):
        if path.is_socket():
            return
        assert proc.poll() is None
        time.sleep(.1)
    raise TimeoutError(path)


def call(cmd, ok=True, **args):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(8)
        s.connect(str(state / 'control.sock'))
        s.sendall(json.dumps(dict(cmd=cmd, **args)).encode()+b'\n')
        reply = json.loads(s.makefile('rb').readline())
        assert reply['ok'] == ok, reply.get('error')
        if ok:
            return reply['status']['tailscale']


with ExitStack() as stack:
    log = stack.enter_context((work / 'go.log').open('w'))
    go = sp.Popen([BIN / 'tailscaled', '--tun=userspace-networking', f'--socket={sock}',
                   f'--statedir={work}/stock', '--port=0', '--no-logs-no-support'],
                  stdout=log, stderr=sp.STDOUT, env=env)
    stack.callback(stop, go)
    ready(sock, go)
    cli = [BIN / 'tailscale', '--socket', sock]
    sp.run([*cli, 'up', '--login-server', url, '--auth-key', f'file:{key}',
            '--hostname', 'go-peer', '--timeout', '15s'], env=env, timeout=20, check=True)
    ip = sp.check_output([*cli, 'ip', '-4'], text=True, env=env, timeout=5).strip()
    (state/'mesh.toml').write_text(f'control_url="{url}"\nhostname="rust-peer"\nlab_peer="{ip}"\n')
    rust = sp.Popen([binary, 'serve-lab', state], env=dict(HOME=str(state), PATH='/usr/bin:/bin',
                    TS_RS_EXPERIMENT='this_is_unstable_software'))
    stack.callback(stop, rust)
    ready(state/'control.sock', rust)
    call('up', vpn='tailscale', login={'auth_key':Path(key).read_text().strip()})
    for _ in range(50):
        time.sleep(.5)
        status = call('status')
        if status.get('lab_replies', 0) >= 2:
            peer = next(p for p in status['peers'] if p['ip'] == ip)
            assert peer['handshake'] and peer['rx'] and peer['tx']
            assert status['live_derps'] and not peer['direct']
            print('PASS: Go peer, DERP only, virtual host, GET, handshake and replies')
            break
    else:
        for line in (work/'go.log').read_text().splitlines():
            if 'derp' in line.lower() and 'key' not in line.lower():
                print(line[:200])
        raise TimeoutError((status.get('live_derps'), status.get('peers')))

    # Only the local, userspace Go fixture advertises a default route.
    assert not peer['exit'] and peer['id']
    call('configure', ok=False, change={'exit_node':peer['id']})
    call('configure', ok=False, change={'exit_node':'missing'})
    sp.run([*cli, 'set', '--advertise-exit-node'], check=True, timeout=10, env=env)
    hs = [BIN/'headscale', '-c', work/'config.yaml', 'nodes']
    nodes = json.loads(sp.check_output([*hs, 'list', '-o', 'json'], timeout=10))
    node = next(n for n in nodes if ip in n['ip_addresses'])
    sp.run([*hs, 'rename', 'lab-exit', '-i', str(node['id']), '--force'],
           timeout=10, check=True, stdout=sp.DEVNULL)
    sp.run([*hs, 'approve-routes', '-i', str(node['id']), '-r', '0.0.0.0/0,::/0'],
           timeout=10, check=True, stdout=sp.DEVNULL)
    for _ in range(40):
        if any(p['ip'] == ip and p['exit'] and p['id'] == peer['id']
               and p['host'] == 'go-peer' and p['dns_name'] == 'lab-exit.test.internal'
               for p in call('status')['peers']):
            print('PASS: Headscale rename preserves system hostname and exit ID', flush=True)
            break
        time.sleep(.25)
    else:
        raise TimeoutError([(p.get('host'), p.get('dns_name'), p['exit']) for p in call('status')['peers']])
    for key in ('accept_dns','accept_routes','allow_lan'):
        assert call('configure', change={key:True})[key]
    selected = call('configure', change={'exit_node':peer['id']})
    assert selected['exit_id'] == selected['active_exit_id'] == peer['id'], selected
    call('configure', ok=False, change={'exit_node':'missing'})
    assert call('status')['exit_id'] == peer['id']
    cleared = call('configure', change='clear_exit')
    assert cleared['exit_id'] is None and cleared['active_exit_id'] is None
    for key in ('allow_lan','accept_routes','accept_dns'):
        assert not call('configure', change={key:False})[key]
    assert cleared['address'] == status['address'] and cleared['state'] == 'up'
    print('PASS: live exit selection, clear, invalid peer, LAN, DNS and routes', flush=True)
    trial = call('configure', change={'trial_exit':peer['id']})
    assert trial['active_exit_id'] == peer['id']
    call('configure', ok=False, change={'exit_node':peer['id']})
    # Deliberately do not send clear_exit. The daemon must recover on its own.
    time.sleep(21)
    for _ in range(10):
        after = call('status')
        if after['exit_id'] is None and after['active_exit_id'] is None and after['lab_replies'] > trial['lab_replies']:
            break
        time.sleep(.5)
    assert after['exit_id'] is None and after['active_exit_id'] is None, (after['exit_id'], after['active_exit_id'], after['state'])
    assert after['lab_replies'] > trial['lab_replies']
    print('PASS: daemon timer restored None without client intervention')

    # A sleeping Mac may pause the monotonic timer. Clear the trial on wake as well.
    resumed = call('configure', change={'trial_exit':peer['id']})
    assert resumed['active_exit_id'] == peer['id']
    call('wake')
    for _ in range(20):
        time.sleep(.25)
        current = call('status')
        if current['rebinds'] > resumed['rebinds'] and current['exit_id'] is None and current['active_exit_id'] is None:
            break
    else:
        raise TimeoutError('Trial exit still selected after wake')
    print('PASS: wake cleared the trial before rebind')
