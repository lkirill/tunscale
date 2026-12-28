"""Use the phase 1 servers, substituting the daemon for the one-shot OpenVPN client."""
from contextlib import ExitStack
from pathlib import Path
import tempfile
import sys
import os
from browser import check_browser

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT/'experiments/phase1'))
from mesh.smoke import Node
from ovpn import smoke

url, key = sys.argv[1:]
check_browser(ROOT/'build/phase2/tunscaled', url)
with tempfile.TemporaryDirectory(prefix='td-', dir='/tmp') as tmp, ExitStack() as stack:
    work = Path(tmp)
    peer = Node(stack, work, 'rust-peer', url, key)
    os.environ.update(PHASE1_URL=url, PHASE1_KEYFILE=key, MESH_PEER_IP=peer.ip)
    smoke.CLIENT = Path(__file__).with_name('client.py').resolve()
    smoke.setup(work)
    smoke.run(work, 'udp', 'otp', 540 if os.environ.get('TUNSCALE_DUAL_SOAK') == '1' else 50)
    smoke.run(work, 'udp', 'cert', 10)
