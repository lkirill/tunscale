#!/usr/bin/env python3
"""Invoked only by the isolated OpenVPN test fixture."""
import json
import os
from pathlib import Path
import socket
import subprocess as sp
import time
import sys

binary = Path(__file__).resolve().parents[2]/'build/phase2/tunscaled'
env = dict(PATH='/usr/bin:/bin', HOME=os.getcwd(), TS_RS_EXPERIMENT='this_is_unstable_software')
envvars = os.environ
cert_only = Path('mode').read_text() == 'cert'
dual_soak = not cert_only and envvars.get('TUNSCALE_DUAL_SOAK') == '1'
if dual_soak:
    env.update(TUNSCALE_LAB_LOAD='1', TUNSCALE_LAB_MIXED='1')
work = Path('cert-state' if cert_only else 'state')
work.mkdir(mode=0o700)
sock = work/'control.sock'
(work/'mesh.toml').write_text(f'''control_url = "{envvars['PHASE1_URL']}"
hostname = "tunscaled-lab"
lab_peer = "{envvars['MESH_PEER_IP']}"
''')
profile = Path('profile.toml').read_text()
for filename in ('client.sha256','client.crt','ca.crt'):
    profile = profile.replace(f'@pki:{filename}@', Path(filename).read_text().strip())
(work/'profiles.toml').write_text(profile)
(work/(Path('client.sha256').read_text().strip()+'.p8')).write_bytes(Path('client.p8').read_bytes())

import tomllib
port=tomllib.loads(profile)["profile"][0]["remotes"][0]["port"]
fixture = f"""client
remote 127.0.0.1 {port}
proto udp
dev tun
remote-random
route-metric 20
verify-x509-name vpn.server name
auth-user-pass
cipher AES-256-GCM
"""
for tag,filename in (("ca","ca.crt"),("key","client.key"),("cert","client.crt")):
    fixture+=f"<{tag}>\n{Path(filename).read_text().strip()}\n</{tag}>\n"


def request(cmd='status', ok=True, **args):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(12)
        s.connect(str(sock))
        s.sendall(json.dumps(dict(cmd=cmd, **args)).encode()+b'\n')
        message=json.loads(s.makefile('rb').readline())
        assert message['ok'] == ok, message
        return message.get('status')

def wait(check, timeout=24):
    until=time.monotonic()+timeout
    while True:
        status=request()
        if check(status):
            return status
        if time.monotonic()>until:
            raise TimeoutError(status)
        time.sleep(.25)

def start():
    p=sp.Popen([binary,'serve-lab',work],env=env)
    for _ in range(100):
        if sock.is_socket():
            return p
        if p.poll() is not None:
            raise RuntimeError('daemon startup failed')
        time.sleep(.05)
    p.kill()
    p.wait()
    raise TimeoutError('daemon startup')

p=start()
try:
    assert sock.stat().st_mode & 0o777 == 0o600
    assert sp.run([binary,'serve-lab',work],env=env,stderr=sp.DEVNULL,timeout=4).returncode
    if cert_only:
        config = f"""client
dev tun
disable-dco
nobind
remote-cert-tls server
verify-x509-name vpn.server name
tls-version-min 1.2
auth-nocache
allow-compression no
connect-retry 1 2
connect-timeout 8
verb 3
remote 127.0.0.1 {port} tcp4-client
remote 127.0.0.1 {port} udp4
<tls-crypt>
{Path('tc.key').read_text().strip()}
</tls-crypt>
""" + fixture[fixture.index('<ca>'):]
        saved=request('save_profile',profile='cert',config=config,replace=False)
        assert saved['profile_servers']['cert']=={'count':2,'random':False}
        for invalid in [0,3]:
            request('up',vpn='openvpn',profile='cert',server_number=invalid,ok=False)
        request('up',vpn='openvpn',profile='cert',server_number=1)
        failed=wait(lambda s:s['openvpn']['state'] in ('failed','up'))['openvpn']
        assert failed['state']=='failed' and failed['server_attempts']==[1]
        assert failed['selected_server']==1
        request('down',vpn='openvpn')
        request('up',vpn='openvpn',profile='cert',server_number=2)
        pinned=wait(lambda s:s['openvpn'].get('lab_replies',0)>=1)['openvpn']
        assert pinned['remote_number']==2 and pinned['remote_count']==2
        assert pinned['selected_server']==2 and pinned['server_attempts']==[2]
        request('down',vpn='openvpn')
        request('up',vpn='openvpn',profile='cert',login={'interactive':True})
        status=wait(lambda s:s['openvpn'].get('lab_replies',0)>=2 or s['openvpn']['state'] in ('waiting','failed'))
        assert status['openvpn']['state']=='up', status['openvpn']
        assert status['openvpn']['server_attempts']==[1,2] and status['openvpn']['remote_number']==2
        print('PASS: strict manual selection, invalid index, automatic fallback and attempt order')
        assert status['openvpn']['dns_skipped'] and not status['openvpn']['dns']['servers']
        assert '10.42.64.0/18' in status['openvpn']['routes']
        print('PASS: unscoped DNS omitted, split route retained')
        print('PASS: certificate-only profile, TLS crypt, two remotes, no login prompt, data replies')
        request('shutdown')
        assert p.wait(timeout=10)==0
        sys.exit(0)
    request('bad_command',ok=False)
    assert request()['profiles']==[]
    request('save_profile',profile='../escape',config=fixture,replace=False,ok=False)
    assert request('save_profile',profile='inline',config=fixture,replace=False)['profiles']==['inline']
    assert request()['profile_servers']['inline']=={'count':1,'random':True}
    assert (work/'profiles/inline.ovpn').stat().st_mode & 0o777 == 0o600
    request('save_profile',profile='inline',config=fixture,replace=False,ok=False)
    request('save_profile',profile='inline',config='invalid',replace=True,ok=False)
    assert (work/'profiles/inline.ovpn').read_text()==fixture
    request('up',vpn='tailscale',login={'auth_key':Path(envvars['PHASE1_KEYFILE']).read_text().strip()})
    def prompt():
        request('up',vpn='openvpn',profile='inline',login={'interactive':True})
        return wait(lambda s:s['openvpn'].get('prompt_id'))['openvpn']
    first=prompt()
    request('remove_profile',profile='inline',ok=False)
    assert first['state']=='waiting' and not first['code_only'] and first['challenge'] is None
    request('down',vpn='openvpn')
    active=prompt()
    answer=dict(profile='inline',login={'username':'tester','password':'012345'})
    request('answer',prompt_id=first['prompt_id'],ok=False,**answer)
    request('answer',prompt_id=active['prompt_id'],profile='other',login={},ok=False)
    request('answer',prompt_id=active['prompt_id'],**answer)
    request('answer',prompt_id=active['prompt_id'],ok=False,**answer)
    print('PASS: interactive login, cancellation, stale and duplicate answers rejected')
    request('up',vpn='openvpn',profile='lab',ok=False)
    both=wait(lambda s: all(s[k].get('lab_replies',0)>=2 for k in ('openvpn','tailscale')))
    assert both['tailscale']['control_url'] == envvars['PHASE1_URL']
    assert both['openvpn']['profile'] == 'inline'
    assert not both['native'] and both['pid']==p.pid
    assert '10.42.64.0/18' in both['openvpn']['routes']
    assert both['openvpn']['dns']['match_domains']==['lab.test']
    assert both['openvpn']['dns']['search_domains']==['lab.test']
    print('PASS: OpenVPN supplied split DNS and short-name search suffix')
    print('Both engines passed data',both,flush=True)
    peer = next(p for p in both['tailscale']['peers'] if p['ip'] == envvars['MESH_PEER_IP'])
    assert peer['handshake'] and peer['rx'] > 0 and peer['tx'] > 0
    if dual_soak:
        start_time = last_ok = time.monotonic()
        start_counts = [both[k]['lab_replies'] for k in ('openvpn','tailscale')]
        previous = start_counts
        report = 60
        while True:
            time.sleep(2)
            current = request()
            counts = [current[k]['lab_replies'] for k in ('openvpn','tailscale')]
            elapsed = time.monotonic() - start_time
            if all(x > y for x,y in zip(counts, previous)):
                last_ok = time.monotonic()
                previous = counts
            assert time.monotonic() - last_ok < 15, counts
            v = current['openvpn']
            assert v['channel']['state'] == 'receiving' and v['channel']['renewals'] == 0
            assert v['drops'] == v['send_errors'] == v['receive_errors'] == 0
            h = v['outbound']
            assert h['other_source'] == h['invalid_length'] == h['checksum_mismatch'] == h['over_mtu'] == 0
            if elapsed >= report:
                print(f'{elapsed:.1f}s simultaneous replies OpenVPN={counts[0]} Tailscale={counts[1]}',flush=True)
                report += 60
            if elapsed >= 480:
                assert h['max_size'] == 1400 and counts[0] - start_counts[0] >= 4700
                print('PASS: 8 minutes simultaneous mixed traffic with one daemon', flush=True)
                break
    addr=both['tailscale']['address']
    request('wake')
    after_wake=wait(lambda s:s['tailscale'].get('rebinds',0)>0 and s['openvpn']['state']=='needs_login')
    assert after_wake['openvpn']['profile']=='inline'
    request('save_profile',profile='inline',replace=True,config=fixture+'static-challenge "Enter your code" 0')
    challenge=prompt()
    assert challenge['challenge']=='Enter your code'
    request('answer',prompt_id=challenge['prompt_id'],ok=False,**answer)
    request('down',vpn='openvpn')
    print('PASS: static challenge needs a separate code')
    request('up',vpn='openvpn',profile='lab')
    wait(lambda s:s['openvpn']['state']=='needs_login')
    request('down',vpn='openvpn')
    assert request()['tailscale']['state']=='up'
    idle = request('disconnect')
    assert all(idle[v]['state'] == 'down' for v in ('tailscale', 'openvpn'))
    assert request()['pid'] == p.pid
    print('PASS: disconnect leaves the service available for a new client')
    request('shutdown')
    assert p.wait(timeout=10)==0 and not sock.exists()
    p=start()
    assert request()['profiles']==['inline']
    assert request('remove_profile',profile='inline')['profiles']==[]
    assert not (work/'profiles/inline.ovpn').exists()
    print('PASS: native profile import, replace, persistence, active guard, removal')
    request('up',vpn='tailscale')
    s=wait(lambda s:s['tailscale'].get('lab_replies',0)>0)
    assert s['tailscale']['address']==addr
    p.terminate()
    assert p.wait(timeout=10)==0 and not sock.exists()
    print('PASS: private socket, singleton, independent control, wake, saved identity, shutdown, SIGTERM')
finally:
    if p.poll() is None:
        p.terminate()
        try:
            p.wait(timeout=8)
        except sp.TimeoutExpired:
            p.kill()
            p.wait()
