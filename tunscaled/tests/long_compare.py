#!/usr/bin/env python3
"""Loopback-only comparison against the lab build of Tunnelblick's OpenVPN."""
import json
from contextlib import nullcontext
import udp_gaps
import os
from pathlib import Path
import socket
import struct
import subprocess as sp
import sys
import tempfile
import time
import tomllib

ROOT = Path(__file__).resolve().parents[2]
LAB = ROOT / 'build/phase2/analysis'
DURATION = int(os.environ.get('COMPARE_SECONDS','7500'))
CLIENT = os.environ.get('COMPARE_CLIENT','rust')
TRANSPORT = os.environ.get('COMPARE_TRANSPORT', 'udp')
if TRANSPORT not in ('udp', 'tcp'):
    raise ValueError('COMPARE_TRANSPORT must be tcp or udp')
PROTO = 'tcp-client' if TRANSPORT == 'tcp' else 'udp'
SIZES = (43,84,511,1200,1280,1351,1399,1400)
PAUSE = os.environ.get('COMPARE_PAUSE') == '1'
GAPS = os.environ.get('COMPARE_UDP_GAPS') == '1'
LIMIT = os.environ.get('COMPARE_UDP_LIMIT') == '1'
ACK_LOSS = os.environ.get('COMPARE_UDP_ACK_LOSS') == '1'
if ACK_LOSS and (GAPS or LIMIT or TRANSPORT != 'udp' or PAUSE):
    raise ValueError('UDP ACK loss requires an isolated UDP run')
if LIMIT and (GAPS or TRANSPORT != 'udp' or PAUSE or DURATION < 160):
    raise ValueError('UDP size test requires >=160s and no other impairments')
if GAPS and (TRANSPORT != 'udp' or PAUSE or DURATION < 310):
    raise ValueError('UDP gaps require at least 310 seconds of uninterrupted echo service')
LOSS_BUDGET = udp_gaps.BUDGET + 4 if GAPS else (62 if LIMIT else 0)


def pause_at(sec):
    if PAUSE and sec == 61:
        Path('pause-echo').touch()
    if PAUSE and sec == 211:
        Path('pause-echo').unlink()


def checksum(data):
    s = sum(w for w, in struct.iter_unpack('!H', data + bytes(len(data)%2)))
    while s > 65535:
        s = (s & 65535) + (s >> 16)
    return struct.pack('!H',s ^ 65535)


def exchange(tun, seq):
    size = SIZES[seq % len(SIZES)]
    src = socket.inet_aton('10.99.0.10')
    dst = socket.inet_aton('10.42.64.1')
    echo = (struct.pack('!BBHHH',8,0,0,0x4f54,seq)+b'omnitun interop').ljust(size-20,b'Z')
    ip = struct.pack('!BBHHHBBH',69,0,size,0,0x4000,64,1,0) + src + dst
    ip = ip[:10] + checksum(ip) + ip[12:]
    af = struct.pack('!I',socket.AF_INET)
    tun.send(af + ip + echo[:2] + checksum(echo) + echo[4:])
    if PAUSE and 61 <= seq <= 210:
        return
    try:
        data = tun.recv(2048)
    except socket.timeout:
        if LIMIT and size > udp_gaps.LIMIT and udp_gaps.SIZE_WINDOW[0]-2 <= seq <= udp_gaps.SIZE_WINDOW[1]+2:
            return False
        if GAPS and udp_gaps.around_gap(seq):
            return False
        raise
    assert data[:4] == af
    p = data[4:]
    assert len(p)==size and p[12:20]==dst+src and p[20]==0 and p[24:]==echo[4:]
    assert checksum(p[:20]) == checksum(p[20:]) == bytes(2)
    return True


def reference(port):
    binary = LAB/CLIENT/'src/openvpn/openvpn'
    host, dev = socket.socketpair(socket.AF_UNIX,socket.SOCK_DGRAM)
    host.settimeout(.75 if GAPS or LIMIT else 4)
    Path('lab-user').write_text('tester\n012345\n')
    args = [binary,'--client','--dev','tun','--proto',PROTO,'--remote','127.0.0.1',str(port),
            '--nobind','--route-noexec','--ifconfig-noexec','--remote-cert-tls','server',
            '--verify-x509-name','vpn.server','name','--ca','ca.crt','--cert','client.crt',
            '--key','client.key','--auth-user-pass','lab-user','--auth-nocache',
            '--reneg-sec','286400','--cipher','AES-256-GCM',
            *(['--explicit-exit-notify','1'] if TRANSPORT == 'udp' else []),
            '--route-metric','47','--remote-random','--verb','3']
    log = Path('reference.log')
    with log.open('w') as stream:
        proc = sp.Popen(args,env=dict(PATH='/usr/bin:/bin',TUNSCALE_TEST_FD=str(dev.fileno())),
                        pass_fds=(dev.fileno(),), stdout=stream,stderr=sp.STDOUT)
    dev.close()
    try:
        until = time.monotonic()+12
        while 'Initialization Sequence Completed' not in log.read_text():
            if proc.poll() is not None or time.monotonic() > until:
                raise RuntimeError('lab OpenVPN startup failed')
            time.sleep(.1)
        start = time.monotonic()
        replies = 0
        for seq in range(1,DURATION+1):
            pause_at(seq)
            if exchange(host,seq):
                replies += 1
            if seq%300 == 0 or seq in (1,10,60,180,450,3605,7205):
                print(f'{seq}s reference replies={replies}',flush=True)
            time.sleep(max(0,start+seq-time.monotonic()))
        assert log.read_text().count('Initialization Sequence Completed') == 1
        assert 'SIGUSR1' not in log.read_text()
        assert replies >= DURATION - LOSS_BUDGET - (150 if PAUSE else 0)
        print(f'reference total replies={replies}', flush=True)
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait(timeout=7)
        host.close()


def rust(port):
    config = f"""client
dev tun
remote 127.0.0.1 {port} {PROTO}
remote-cert-tls server
verify-x509-name vpn.server name
auth-user-pass
auth-nocache
remote-random
route-metric 47
{"explicit-exit-notify 1" if TRANSPORT == 'udp' else ""}
cipher AES-256-GCM
reneg-sec 286400
"""
    for tag,name in [('ca','ca.crt'),('cert','client.crt'),('key','client.key')]:
        config += f"<{tag}>\n{Path(name).read_text().strip()}\n</{tag}>\n"
    work = Path('state')
    work.mkdir(mode=0o700)
    env = dict(PATH='/usr/bin:/bin',HOME=os.getcwd(),TS_RS_EXPERIMENT='this_is_unstable_software',
               TUNSCALE_LAB_MIXED='1')
    binary = ROOT/'build/phase2/tunscaled' if CLIENT=='rust' else LAB/CLIENT
    proc = sp.Popen([binary,'serve-lab',work],env=env)
    def request(cmd='status',**args):
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(5)
            s.connect('state/control.sock')
            s.sendall(json.dumps(dict(cmd=cmd,**args)).encode()+b'\n')
            res = json.loads(s.makefile('rb').readline())
            assert res['ok'],res.get('error')
            return res['status']['openvpn']
    try:
        until = time.monotonic()+10
        while not Path('state/control.sock').exists():
            assert time.monotonic()<until
            time.sleep(.05)
        request('save_profile',profile='night',config=config,replace=False)
        request('up',vpn='openvpn',profile='night',login=dict(username='tester',password='012345'))
        start = time.monotonic()
        max_gap = 0
        for sec in range(1,DURATION+1):
            time.sleep(max(0,start+sec-time.monotonic()))
            pause_at(sec)
            v=request()
            if v['state']=='connecting' and sec < 10:
                continue
            assert v['state']=='up',(sec,v['state'])
            c=v['channel']
            if sec%300==0 or sec in (1,10,60,180,450,3605,7205) or os.getenv('TUNSCALE_FAST_COMPARE'):
                print(f'{sec}s Rust replies={v["lab_replies"]} renewals={c["renewals"]} login_updates={v.get("auth_updates", 0)} drops={v["drops"]}',flush=True)
            if sec>10:
                if GAPS and udp_gaps.around_gap(sec):
                    continue
                if PAUSE and 61 <= sec <= 215:
                    if sec==90:
                        baseline = v['lab_replies'], v['keepalives']
                    if sec==205:
                        assert v['lab_replies']==baseline[0] and v['keepalives']>baseline[1]
                        assert c['state']=='stalled' and v['gateway_check']=='answered'
                        print('PASS: gateway replied during data pause, keepalives continued',flush=True)
                else:
                    if c['last_rx'] is None or c['last_rx']>=6:
                        print('gap', sec, c, 'tx/rx/keepalives',v['tx'],v['rx'],v['keepalives'],
                              'at server',len(Path('measurements').read_text().splitlines()),flush=True)
                    max_gap = max(max_gap,c['last_rx'] if c['last_rx'] is not None else sec)
                assert not any(v['outbound'][k] for k in ('other_source','invalid_length','checksum_mismatch','over_mtu'))
                assert v['send_errors']==v['receive_errors']==v['drops']==0
        # openvpn.rs publishes status before running each lab echo check.
        # The final reply is visible only on the following tick.
        print(f'Rust total at last sample={v["lab_replies"]}, max age outside gaps={max_gap}s',flush=True)
        assert max_gap<6, max_gap
        assert v['lab_replies']>=DURATION-5-LOSS_BUDGET-(150 if PAUSE else 0)
        interval = 3600
        if os.getenv('TUNSCALE_REFRESH_COMPARE')=='1':
            interval = 270
        if os.getenv('TUNSCALE_FAST_COMPARE')=='1':
            interval = 30
        expected = (DURATION-10)//interval
        if expected:
            assert v.get('auth_updates',0)>=2 and v['channel']['renewals']>=expected
        request('shutdown')
        assert proc.wait(timeout=8)==0
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait(timeout=10)


if __name__=='__main__':
    os.umask(0o077)
    assert os.geteuid()!=0 and __debug__
    assert CLIENT in ('rust','pre-refresh','pre-ack','tb-3021') and 15 <= DURATION <= 14400
    assert not PAUSE or DURATION>=230
    if len(sys.argv)==1:
        sys.path.insert(0,str(ROOT/'experiments/phase1'))
        from ovpn import smoke
        os.environ['TUNSCALE_LONG_COMPARE']='1'
        smoke.CLIENT=Path(__file__).resolve()
        with tempfile.TemporaryDirectory(prefix='td-night-',dir='/tmp') as tmp:
            work=Path(tmp)
            smoke.setup(work)
            (work/'check-sizes').touch()
            if os.environ.get('COMPARE_DELAY') == '1':
                (work/'delay-echo').touch()
            smoke.run(work,TRANSPORT,'soak',DURATION+20)
            rows=[tuple(map(int,l.split())) for l in (work/'measurements').read_text().splitlines()]
            assert len(rows)>=DURATION-5-(LOSS_BUDGET if GAPS else 0) and all(ok for size,ok in rows)
            assert set(size for size,ok in rows)==set(SIZES)
            print(f'PASS {CLIENT} {TRANSPORT}: {len(rows)} server observations, eight sizes, valid source, no restart',flush=True)
    else:
        port=tomllib.loads(Path('profile.toml').read_text())['profile'][0]['remotes'][0]['port']
        fixture = udp_gaps.local_link(port, size_limit=LIMIT, ack_loss=ACK_LOSS)
        with (fixture if GAPS or LIMIT or ACK_LOSS else nullcontext(port)) as local_port:
            (reference if CLIENT=='tb-3021' else rust)(local_port)
