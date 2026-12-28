"""Loopback-only link fixture for long_compare's generated OpenVPN server."""
from contextlib import contextmanager
import select
import socket
import threading
import time

# Two short outages and one inbound-only interruption. The last two overlap
# token refresh and server-initiated renegotiation in the accelerated lab.
WINDOWS = [(25, 35, 'both'), (117, 125, 'in'), (264, 276, 'both')]
# On the return path suppress only UDP datagrams over 1250 bytes for
# 120 seconds. Four out of eight payload sizes in long_compare exceed it.
SIZE_WINDOW = (25, 145)
LIMIT = 1250
BUDGET = sum(end - start for start, end, _ in WINDOWS)


def around_gap(second):
    return any(lo - 2 <= second <= hi + 5 for lo, hi, _ in WINDOWS)


@contextmanager
def local_link(server_port, *, size_limit=False, ack_loss=False):
    stop = threading.Event()
    losses = [0] * (1 if size_limit or ack_loss else len(WINDOWS))
    repeated = False
    largest = {4: 0, 5: 0}
    short = 0
    with socket.socket(type=socket.SOCK_DGRAM) as client, socket.socket(type=socket.SOCK_DGRAM) as server:
        client.bind(('127.0.0.1', 0))
        server.connect(('127.0.0.1', server_port))

        def transfer():
            nonlocal short, repeated
            peer = start = None
            missing = set()
            while not stop.is_set():
                for sock in select.select([client, server], [], [], .1)[0]:
                    if sock is client:
                        packet, addr = client.recvfrom(65535)
                        if peer is None:
                            peer, start = addr, time.monotonic()
                        if addr != peer:
                            continue
                    else:
                        packet = server.recv(65535)
                    elapsed = time.monotonic() - start
                    # The generated soak profile has no outer control wrapper.
                    # Only inspect the ACK list for the initial key on loopback.
                    if ack_loss and sock is client and len(packet) >= 10 and packet[0] in (4 << 3, 5 << 3):
                        opcode, count = packet[0] >> 3, packet[9]
                        largest[opcode] = max(largest[opcode], count)
                        ids = {packet[10+i*4:14+i*4] for i in range(count)}
                        if opcode == 5 and ids and not losses[0]:
                            missing = ids
                            losses[0] += 1
                            continue
                        if ids & missing:
                            repeated = True
                    if size_limit and sock is server and SIZE_WINDOW[0] <= elapsed < SIZE_WINDOW[1]:
                        if len(packet) > LIMIT:
                            losses[0] += 1
                            continue
                        short += 1
                    for i, (lo, hi, direction) in enumerate(() if size_limit or ack_loss else WINDOWS):
                        if lo <= elapsed < hi and (sock is server or direction == 'both'):
                            losses[i] += 1
                            break
                    else:
                        if sock is client:
                            server.send(packet)
                        else:
                            client.sendto(packet, peer)

        thread = threading.Thread(target=transfer, daemon=True)
        thread.start()
        try:
            yield client.getsockname()[1]
            assert all(losses), losses
            if ack_loss:
                print('Repeated ACK:', repeated, 'max piggyback / standalone:', largest[4], largest[5], flush=True)
                assert repeated and largest[4] <= 4 and 0 < largest[5] <= 8
            if size_limit:
                assert 58 <= losses[0] <= 62 and short >= 58, (losses, short)
                print('Short return datagrams forwarded:', short, flush=True)
        finally:
            stop.set()
            thread.join(timeout=1)
            print('Dropped datagrams per interval:', losses, flush=True)
