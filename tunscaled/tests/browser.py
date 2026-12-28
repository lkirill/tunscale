"""Fresh identity without an auth key must reach interactive sign-in, even with netmon."""
import json
from pathlib import Path
import socket
import subprocess as sp
import tempfile
import time


def check_browser(binary, url):
    assert url.startswith('http://127.0.0.1:')
    with tempfile.TemporaryDirectory(prefix='td-browser-',dir='/tmp') as tmp:
        root = Path(tmp)
        (root/'mesh.toml').write_text(f'control_url="{url}"\nhostname="tunscale-experimental"\n')
        proc = sp.Popen([binary, 'serve', tmp], env=dict(HOME=tmp, PATH='/usr/bin:/bin',
                        TS_RS_EXPERIMENT='this_is_unstable_software'))
        def call(**request):
            with socket.socket(socket.AF_UNIX) as s:
                s.settimeout(8)
                s.connect(str(root/'control.sock'))
                s.sendall(json.dumps(request).encode()+b'\n')
                return json.loads(s.makefile('rb').readline())['status']['tailscale']
        try:
            for _ in range(100):
                if (root/'control.sock').is_socket():
                    break
                time.sleep(.05)
            call(cmd='up',vpn='tailscale')
            for _ in range(60):
                status = call(cmd='status')
                if status.get('state') == 'failed':
                    raise RuntimeError(status.get('error'))
                if status.get('auth_url'):
                    assert status['control_url'] == url
                    assert status['auth_url'].startswith(url+'/')
                    print('PASS: new device received a local browser login URL',flush=True)
                    break
                time.sleep(.25)
            else:
                raise TimeoutError('No browser URL, backend: '+str(status.get('backend')))
            call(cmd='shutdown')
            assert proc.wait(timeout=10)==0
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=8)
                except sp.TimeoutExpired:
                    proc.kill()
                    proc.wait()


if __name__ == '__main__':
    import sys
    check_browser(Path(sys.argv[1]).resolve(), sys.argv[2])
