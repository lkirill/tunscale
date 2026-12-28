#!/usr/bin/env python3
"""Long running loopback-only OpenVPN test, no macOS network changes."""
import json
import os
from pathlib import Path
import socket
import subprocess as sp
import sys
import tempfile
import time
import tomllib

ROOT = Path(__file__).resolve().parents[2]
PATH_TEST = os.environ.get("TUNSCALE_TEST_INGRESS") == "1"
STEADY = PATH_TEST or os.environ.get('TUNSCALE_TEST_STEADY') == '1'
LOAD = PATH_TEST or STEADY and os.environ.get('TUNSCALE_LAB_LOAD') == '1'
MIXED = LOAD and os.environ.get('TUNSCALE_LAB_MIXED') == '1'
SECONDS = 600 if MIXED else 420 if LOAD else 300
SEND_ERROR = os.environ.get('TUNSCALE_LAB_SEND_ERROR') == '1'
EXIT_CHECK = os.environ.get('TUNSCALE_LAB_EXIT_CHECK') == '1'


def run_client():
    port = tomllib.loads(Path('profile.toml').read_text())['profile'][0]['remotes'][0]['port']
    config = f"""client
dev tun
remote 127.0.0.1 {port} udp
remote-cert-tls server
verify-x509-name vpn.server name
auth-user-pass
cipher AES-256-GCM
reneg-sec {3600 if STEADY else 60}
"""
    if EXIT_CHECK:
        config += 'explicit-exit-notify 1\n'
    for tag, name in [('ca','ca.crt'),('cert','client.crt'),('key','client.key')]:
        config += f"<{tag}>\n{Path(name).read_text().strip()}\n</{tag}>\n"
    work = Path('state')
    work.mkdir(mode=0o700)
    sock = work/'control.sock'
    def request(cmd='status', **args):
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(4)
            s.connect(str(sock))
            s.sendall(json.dumps(dict(cmd=cmd, **args)).encode()+b'\n')
            res = json.loads(s.makefile('rb').readline())
            assert res['ok'], res.get('error')
            return res['status']['openvpn']
    env = dict(PATH='/usr/bin:/bin', HOME=os.getcwd(), TS_RS_EXPERIMENT='this_is_unstable_software')
    if MIXED:
        Path('check-sizes').touch()
        env['TUNSCALE_LAB_MIXED'] = '1'
    if PATH_TEST:
        Path("pause-after-501").touch()
    if LOAD:
        env['TUNSCALE_LAB_LOAD'] = '1'
    if SEND_ERROR:
        env['TUNSCALE_LAB_SEND_ERROR'] = '1'
    proc = sp.Popen([ROOT/'build/phase2/tunscaled','serve-lab',work],env=env)
    try:
        for _ in range(100):
            if sock.exists():
                break
            time.sleep(.05)
        request('save_profile', profile='soak', config=config, replace=False)
        if EXIT_CHECK:
            log = Path('server.log')
            def notified():
                return log.read_text().count('OCC exit message received')
            for attempt in range(8):
                request('up',vpn='openvpn',profile='soak',login=dict(username='tester',password='012345'))
                until = time.monotonic() + 10
                while request().get('lab_replies', 0) < 1:
                    assert time.monotonic() < until, 'No data before disconnect'
                    time.sleep(.1)
                previous = notified()
                assert request('down', vpn='openvpn')['state'] == 'down'
                until = time.monotonic() + 1
                while notified() == previous and time.monotonic() < until:
                    time.sleep(.05)
                print(f'cycle {attempt+1}: observed exits={notified()}', flush=True)
            assert notified() == 8
            request('shutdown')
            assert proc.wait(timeout=8)==0
            return
        request('up',vpn='openvpn',profile='soak',login=dict(username='tester',password='012345'))
        start = time.monotonic()
        pause = Path('pause-echo')
        reconnect = os.environ.get('TUNSCALE_TEST_RECONNECT') == '1'
        pause_at = 8 if reconnect else 98
        stalled = recovered = False
        last_reply = last_print = 0
        renewals = 0
        while True:
            t = time.monotonic()-start
            v = request()
            assert v['state'] in ('connecting','up'), v
            if v['state']=='connecting':
                assert t < 15
                time.sleep(.2)
                continue
            c = v['channel']
            if SEND_ERROR:
                assert t < 12
                if v['lab_replies'] >= 3:
                    assert v['send_errors'] == 1 and v['receive_errors'] == 0
                    assert v['tx'] == v['rx'] == v['lab_replies']
                    assert c['state'] == 'receiving'
                    print(f'PASS: 1 send error, tx={v["tx"]}, rx={v["rx"]}, connection recovered', flush=True)
                    break
                time.sleep(.2)
                continue
            if PATH_TEST:
                assert t < 140 and not v['drops']
                path = v['ingress']
                assert path['writes'] is None  # lab uses in-memory TUN
                if not stalled and v.get('gateway_check') == 'answered':
                    delta = path['since_payload']
                    assert pause.exists() and c['state'] == 'stalled'
                    assert v['rx'] == path['queued'] == v['lab_replies'] == 501
                    assert delta['keepalives'] > 0 and delta['occ'] == 1
                    assert delta['frames'] == delta['data'] == delta['keepalives'] + delta['occ']
                    assert path['last_gateway'] is not None
                    print('PASS: payload paused at 501, gateway answered, delta', delta, flush=True)
                    stalled = True
                    pause.unlink()
                if stalled and v['lab_replies'] > 550:
                    assert v['rx'] == path['queued'] == v['lab_replies']
                    assert c['state'] == 'receiving' and v.get('gateway_check') is None
                    assert path['since_payload']['frames'] == 0
                    print('PASS: recovered on same session, replies', v['rx'], flush=True)
                    break
                time.sleep(.2)
                continue
            if STEADY:
                # Exercise a single uninterrupted session through the reported 3-minute stall.
                assert c['renewals'] == 0 and not v['drops'] and c['state'] != 'stalled'
                if t > 10:
                    assert c['last_rx'] is not None and c['last_rx'] < 5
                if t-last_print >= 30:
                    print(f'{t:.1f}s replies={v["lab_replies"]}', flush=True)
                    last_print = t
                if t >= SECONDS:
                    if MIXED:
                        rows = [tuple(map(int, row.split())) for row in Path('measurements').read_text().splitlines()]
                        assert all(valid for size, valid in rows)
                        assert {size for size, valid in rows} == {43, 84, 511, 1200, 1280, 1351, 1399, 1400}
                        assert v['lab_replies'] >= 5900 and v['tx'] == v['rx'] == v['lab_replies']
                        assert v['send_errors'] == v['receive_errors'] == 0
                        print(f'PASS: {len(rows)} valid source and checksum observations at 8 sizes', flush=True)
                    assert v['lab_replies'] >= (4100 if LOAD else 290)
                    print(f'PASS: {SECONDS}s, {v["lab_replies"]} replies without renewals or induced pauses', flush=True)
                    break
                time.sleep(.5)
                continue
            if t >= pause_at and not pause.exists() and not stalled:
                pause.touch()
                at_pause = v['keepalives']
                print('Pausing payload replies, leaving OpenVPN keepalives running',flush=True)
            if c['state']=='stalled' and not stalled:
                assert pause.exists() and v['keepalives'] > at_pause
                stalled = True
                before = v['lab_replies']
                deadline = time.monotonic() + 10
                while v.get('gateway_check') != 'answered' and time.monotonic() < deadline:
                    time.sleep(.25)
                    v = request()
                assert v['gateway_check'] == 'answered', v.get('gateway_check')
                assert v['channel']['state'] == 'stalled' and before == v['lab_replies']
                assert v['send_errors'] == v['receive_errors'] == 0
                print('PASS: gateway replied while data remained stalled', flush=True)
                pause.unlink()
                print(f'{t:.1f}s detected stall, {c["unanswered"]}s unanswered',flush=True)
                if reconnect:
                    assert request('down', vpn='openvpn')['state'] == 'down'
                    request('up', vpn='openvpn', profile='soak', login={'interactive': True})
                    deadline = time.monotonic() + 15
                    answered = False
                    while time.monotonic() < deadline:
                        current = request()
                        if current['state'] == 'failed':
                            raise AssertionError(current.get('error', 'reconnect failed'))
                        if current.get('prompt_id') and not answered:
                            request('answer', prompt_id=current['prompt_id'], profile='soak',
                                    login=dict(username='tester', password='012345'))
                            answered = True
                        if current.get('lab_replies', 0) >= 3:
                            assert answered and current['channel']['state'] == 'receiving'
                            assert current['channel']['renewals'] == 0
                            print('PASS: reconnect after stall, new prompt, fresh counters and replies', flush=True)
                            break
                        time.sleep(.2)
                    else:
                        raise TimeoutError('no replies after reconnect')
                    break
            if stalled and not recovered and v['lab_replies']>before and c['state']=='receiving':
                recovered = True
                print(f'{t:.1f}s payload resumed',flush=True)
            if t>165:
                assert recovered
            if c['renewals']!=renewals or t-last_print>=15:
                print(f'{t:.1f}s renewals={c["renewals"]} replies={v["lab_replies"]} keepalives={v["keepalives"]} drops={v["drops"]}', flush=True)
                last_print=t
                renewals=c['renewals']
            if v['lab_replies']!=last_reply:
                last_reply=v['lab_replies']
                last_ok=t
            if t>10 and not pause_at<=t<=165:
                assert last_reply and t-last_ok<8, v
            if t>=300:
                minimum = 4 if os.environ.get('TUNSCALE_CLIENT_RENEWAL') == '1' else 9
                assert recovered and c['renewals']>=minimum and last_reply>225 and c['state']=='receiving'
                print(f'PASS: {t:.1f}s, {c["renewals"]} completed renewals, {last_reply} replies, stall + recovery',flush=True)
                break
            time.sleep(.5)
        request('shutdown')
        assert proc.wait(timeout=8)==0
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait(timeout=10)


if __name__ == '__main__':
    if len(sys.argv)==1:
        sys.path.insert(0,str(ROOT/'experiments/phase1'))
        from ovpn import smoke
        smoke.CLIENT=Path(__file__).resolve()
        with tempfile.TemporaryDirectory(prefix='td-soak-',dir='/tmp') as tmp:
            smoke.setup(Path(tmp))
            smoke.run(Path(tmp),'udp','otp' if STEADY else 'soak',SECONDS + 10)
    else:
        run_client()
