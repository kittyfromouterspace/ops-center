#!/usr/bin/env python3
"""Probe: one DNS A query against a resolver, exit-code verdict.

Usage: dns_probe.py <server-ip> <name> [<expected-ip>]

Exit 0 iff the response is NOERROR with >=1 A answer (and, when an expected
IP is given, that IP is among the answers). Prints one diagnostic line.

Used by the unbound role's post-cutover verification. Exists because
many hosts have no dig/nslookup in the base image (dnsutils is not installed),
while python3 always is.
"""
import socket
import struct
import sys


def encode_name(name):
    out = b""
    for part in name.rstrip(".").split("."):
        out += bytes([len(part)]) + part.encode()
    return out + b"\x00"


def skip_name(pkt, off):
    while True:
        n = pkt[off]
        if n == 0:
            return off + 1
        if n & 0xC0 == 0xC0:  # compression pointer: always 2 bytes, terminal
            return off + 2
        off += 1 + n


def query(server, name):
    qname = encode_name(name)
    pkt = b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00" + qname + struct.pack("!HH", 1, 1)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(5)
    sock.sendto(pkt, (server, 53))
    data, _ = sock.recvfrom(4096)
    sock.close()

    rcode = data[3] & 0xF
    ancount = struct.unpack("!H", data[6:8])[0]
    off = 12 + len(qname) + 4
    answers = []
    for _ in range(ancount):
        off = skip_name(data, off)
        rtype, _rclass, _ttl, rdlen = struct.unpack("!HHIH", data[off:off + 10])
        off += 10
        if rtype == 1 and rdlen == 4:
            answers.append(socket.inet_ntoa(data[off:off + 4]))
        off += rdlen
    return rcode, answers


def main():
    server, name = sys.argv[1], sys.argv[2]
    expected = sys.argv[3] if len(sys.argv) > 3 else None
    try:
        rcode, answers = query(server, name)
    except Exception as exc:  # timeout, refused, malformed — all FAIL
        print(f"{name} via {server}: ERROR {exc} -> FAIL")
        return 1
    ok = rcode == 0 and len(answers) >= 1 and (expected is None or expected in answers)
    print(f"{name} via {server}: rcode={rcode} answers={answers} -> {'OK' if ok else 'FAIL'}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
