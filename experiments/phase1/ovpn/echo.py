#!/usr/bin/python3
"""Stand-in for the server's TUN. Only reply to the interop client's IPv4 echo."""
import os
import signal
import socket
import struct
import time


def checksum(data):
    padded = data + bytes(len(data) % 2)
    total = sum(word for word, in struct.iter_unpack("!H", padded))
    while total > 65535:
        total = (total & 65535) + (total >> 16)
    return struct.pack("!H", total ^ 65535)


signal.signal(signal.SIGINT, lambda *_: exit(0))
tun = socket.socket(fileno=int(os.environ["TUNTAP_SOCKET_FD"]))
tun.settimeout(45)
prefix = struct.pack("!I", socket.AF_INET) if os.getenv("TUNSCALE_TEST_UTUN") == "1" else b""
sent = 0
while True:
    frame = tun.recv(2048)
    if not frame.startswith(prefix):
        continue
    ip = bytearray(frame[len(prefix):])
    if (len(ip) < 28 or ip[0] != 0x45 or ip[9] != 1 or ip[20:22] != b"\x08\x00"
            or ip[16:20] != socket.inet_aton("10.42.64.1") or ip[28:43] != b"omnitun interop"
            or ip[43:] != b"Z" * (len(ip) - 43)
            or len(ip) != int.from_bytes(ip[2:4], 'big')
            or checksum(ip[:20]) != bytes(2) or checksum(ip[20:]) != bytes(2)):
        continue
    if os.path.exists("check-sizes"):
        with open("measurements", "a") as out:
            print(len(ip), int(ip[12:16] == socket.inet_aton("10.99.0.10")), file=out)
    if os.path.exists("pause-echo"):
        continue
    if os.path.exists("delay-echo"):
        time.sleep(0.020)
    ip[12:16], ip[16:20] = ip[16:20], ip[12:16]  # IP header checksum unchanged
    ip[20:24] = bytes(4)
    ip[22:24] = checksum(ip[20:])
    tun.send(prefix + ip)
    sent += 1
    if sent == 501 and os.path.exists("pause-after-501"):
        open("pause-echo", "a").close()
