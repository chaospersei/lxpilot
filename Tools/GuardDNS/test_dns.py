"""Loopback only. No changes to launchd, DNS settings, routes or packet filter."""
import concurrent.futures
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'GuardProbe' / 'PF'))
from selective import ask, require, stop

def check(port, server, transform, expected):
    with concurrent.futures.ThreadPoolExecutor(1) as pool:
        result = pool.submit(ask, port, 'www.example.test', 1)
        query, client = server.recvfrom(1024)
        response = query[:2] + bytes.fromhex('81800001000100000000') + query[12:]
        response += bytes.fromhex('c00c00010001000000010004') + socket.inet_aton('198.19.0.5')
        server.sendto(transform(response), client)
        require(result.result() == expected, 'Unexpected reply')

def run():
    binary = Path(os.environ['LXPILOT_GUARD_FIXTURES']) / 'LxGuardDNS'
    with tempfile.TemporaryDirectory() as work, socket.socket(type=socket.SOCK_DGRAM) as upstream:
        policy = Path(work) / 'policy.json'
        policy.write_text(json.dumps({'domains':['example.test'], 'addresses':[]}))
        upstream.bind(('127.0.0.1', 0))
        upstream.settimeout(1)
        with socket.socket() as reserve:
            reserve.bind(('127.0.0.1', 0))
            port = reserve.getsockname()[1]
        gate = Path(work) / 'ready'
        helper = subprocess.Popen([binary, str(port), str(upstream.getsockname()[1]), policy, gate])
        try:
            for _ in range(30):
                try:
                    require(ask(port, 'example.test', 65, True) is None, 'Expected empty HTTPS answer')
                    break
                except OSError:
                    time.sleep(.1)
            else:
                raise RuntimeError('No listener')
            require(ask(port, 'www.example.test', 1) is None, 'Premature FakeIP')
            gate.touch()
            require(ask(port, 'badexample.test', 1) is None, 'Suffix boundary')
            check(port, upstream, lambda data: data[:-4] + socket.inet_aton('192.0.2.1'), None)
            check(port, upstream, lambda data: b'XX' + data[2:], None)
            check(port, upstream, lambda data: data.replace(b'www', b'zzz'), None)
            check(port, upstream, lambda data: data[:5], None)
            check(port, upstream, lambda data: data[:-1], None)
            require(ask(port, 'timeout.example.test', 1) is None, 'Timeout must yield NODATA')
            upstream.recvfrom(1024)
            check(port, upstream, lambda data: data, '198.19.0.5')
            gate.unlink()
            require(ask(port, 'www.example.test', 1, True) is None, 'Stale FakeIP')
            gate.touch()
            check(port, upstream, lambda data: data, '198.19.0.5')
            print('PASS: readiness, non-FakeIP, mismatch, truncation, timeout, recovery, suffix boundary')
        finally:
            stop(helper)

if __name__ == '__main__':
    run()
