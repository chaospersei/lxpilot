"""Loopback only. Exercise the standalone DNS binary against a temporary TLS server."""
import concurrent.futures
import contextlib
import hashlib
import http.server
import json
import os
from pathlib import Path
import select
import socket
import ssl
import subprocess
import tempfile
import threading
import time

from test_dns import ask, check, require, stop

REV = 'aabbccdd00112233'
HOME = f'home {REV} 0000000000000001\n'
ROAD = 'road 0000000000000003\n'
NAME = 'www.example.test'


class API(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        self.server.errors.append('Unexpected GET')
        self.send_error(404)

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        self.server.received.append(body)
        if (self.path != '/api/lxpilot/dns' or self.headers.get('Cookie')
                or self.headers.get_all('Authorization') != ['Bearer ' + 'a' * 64]
                or self.headers.get('Content-Type') != 'application/json'
                or body != dict(api_version=1, revision=REV, name=NAME, type=body.get('type'))
                or body['type'] not in ('A', 'AAAA')):
            self.server.errors.append('Invalid HTTP request')
            self.send_error(400)
            return
        hook, status, changes = self.server.scenario
        if hook:
            hook()
        answer = dict(body, address='198.18.0.9' if body['type'] == 'A' else '2001:2::9')
        answer.update(changes)
        payload = json.dumps(answer).encode()
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Set-Cookie', 'unrelated=example')
        self.send_header('Content-Length', str(len(payload)))
        if status == 307:
            self.send_header('Location', '/wrong')
        self.end_headers()
        try:
            self.wfile.write(payload)
        except OSError:
            pass  # Deliberately delayed and oversized responses can be cancelled.


@contextlib.contextmanager
def dns(binary, policy, gate, config, upstream):
    with socket.socket() as reserve:
        reserve.bind(('127.0.0.1', 0))
        port = reserve.getsockname()[1]
    child = subprocess.Popen([binary, str(port), str(upstream.getsockname()[1]), policy, gate, config])
    try:
        for _ in range(50):
            try:
                require(ask(port, NAME, 65, True) is None, 'Expected empty HTTPS answer')
                break
            except OSError:
                time.sleep(.05)
        else:
            raise RuntimeError('No listener')
        yield port
    finally:
        stop(child)


def exercise(folder, server, upstream, pin):
    binary = folder / 'LxGuardDNS'
    policy = folder / 'policy.json'
    policy.write_text(json.dumps({'domains': [NAME, 'example.test'], 'addresses': []}))
    config = folder / 'home.json'
    gate = folder / 'ready'

    def publish(text):
        temp = folder / 'gate.tmp'
        temp.write_text(text)
        temp.replace(gate)

    def access(fingerprint, mode):
        config.touch(mode=0o600)
        config.write_text(json.dumps(dict(gateway='127.0.0.1', port=str(server.server_port),
                                          token='a' * 64, fingerprint=fingerprint)))
        config.chmod(mode)

    def expire():
        old = time.time() - 13
        os.utime(gate, (old, old))

    def verify(kind, expected):
        run = subprocess.run([binary, '--verify-home', config, policy, REV, kind],
                             timeout=3, capture_output=True)
        require((run.returncode == 0) == expected and not run.stdout and not run.stderr,
                'Preflight failed or produced output')

    server.scenario = None, 200, {}
    server.received, server.errors = [], []
    for fingerprint, mode in [('0' * 64, 0o600), (pin, 0o644)]:
        access(fingerprint, mode)
        verify('A', False)
        publish(HOME)
        with dns(binary, policy, gate, config, upstream) as port:
            require(ask(port, NAME, 1) is None, 'Invalid credentials accepted')
            require(not server.received, 'Sent a request without valid pin or permissions')

    access(pin, 0o600)
    with dns(binary, policy, gate, config, upstream) as port:
        for bad in ['', HOME.rstrip(), HOME + 'x', HOME.replace(REV, 'wrong'), 'road bad\n']:
            publish(bad)
            require(ask(port, NAME, 1) is None, 'Invalid gate')
        publish(HOME)
        expire()
        require(ask(port, NAME, 1) is None, 'Expired gate')
        publish(HOME.replace('home', 'home4'))
        require(ask(port, NAME, 28, True) is None, 'IPv6 disabled')
        require(ask(port, 'badexample.test', 1) is None, 'Unprotected question forwarded')
        require(not server.received, 'Unexpected API request')
        require(ask(port, NAME.upper(), 1) == '198.18.0.9', 'Home A')
        publish(HOME)
        require(ask(port, NAME, 28, True) == '2001:2::9', 'Home AAAA')
        # A browser can request many records at once. LxWrt rejects the fifth
        # concurrent request, even when the requests are for different families.
        pending = peak = 0
        lock = threading.Lock()

        def delayed():
            nonlocal pending, peak
            with lock:
                pending += 1
                peak = max(peak, pending)
            time.sleep(.045)
            with lock:
                pending -= 1

        server.scenario = delayed, 200, {}
        with concurrent.futures.ThreadPoolExecutor(16) as pool:
            replies = list(pool.map(lambda kind: ask(port, NAME, kind), [1, 28] * 8))
        require(replies == ['198.18.0.9', '2001:2::9'] * 8 and 0 < peak <= 4, 'Home DNS concurrency')
        server.scenario = None, 200, {}
        for kind, change in [(1, dict(address='198.19.0.8')), (1, dict(address='192.0.2.1')),
                             (1, dict(address='198.18.0.9\0bad')), (1, dict(type='AAAA')),
                             (28, dict(address='2001:2:1::1')), (28, dict(address='fd7a:6c78:7069:1::1')),
                             (28, dict(address='198.18.0.8')), (1, dict(name='else.example.test')),
                             (1, dict(revision='0' * 16)), (1, dict(api_version=2)), (1, dict(pad='x' * 2048))]:
            server.scenario = None, 200, change
            require(ask(port, NAME, kind) is None, 'Invalid API reply accepted')
        for code in (307, 401, 403, 404, 500):
            server.scenario = None, code, {}
            require(ask(port, NAME, 1) is None, 'Unexpected HTTP status accepted')
        for hook in [lambda: publish(HOME[:-2] + '2\n'), lambda: publish(ROAD),
                     gate.unlink, expire, lambda: time.sleep(1.1)]:
            publish(HOME)
            server.scenario = hook, 200, {}
            count = len(server.received)
            require(ask(port, NAME, 1) is None, 'Late home answer escaped')
            require(len(server.received) == count + 1, 'Expected one request')
        publish(HOME)
        server.scenario = gate.touch, 200, {}
        require(ask(port, NAME, 1) == '198.18.0.9', 'Freshness heartbeat changed generation')
        require(not select.select([upstream], [], [], 0)[0], 'Home query fell back to road')
        publish(ROAD)
        with concurrent.futures.ThreadPoolExecutor(1) as pool:
            pending = pool.submit(ask, port, NAME, 1)
            data, peer = upstream.recvfrom(1024)
            publish(HOME)
            upstream.sendto(data[:2] + bytes.fromhex('81800001000100000000') + data[12:]
                            + bytes.fromhex('c00c00010001000000010004') + socket.inet_aton('198.19.0.5'), peer)
            require(pending.result() is None, 'Late road answer escaped')
        count = len(server.received)
        publish(ROAD)
        check(port, upstream, lambda data: data, '198.19.0.5')
        require(len(server.received) == count and not server.errors, 'Wrong HTTP request')
    server.scenario = None, 200, {}
    verify('A', True)
    verify('AAAA', True)
    verify('HTTPS', False)
    server.scenario = None, 200, dict(address='198.19.0.1')
    verify('A', False)
    require(len(server.received) == count + 3 and not server.errors, 'Wrong preflight request')
    print('PASS: CLI, HTTPS pin, permissions, Bearer, A/AAAA, gate expiry, both generations, malformed replies, no fallback')


def run():
    with tempfile.TemporaryDirectory() as work, socket.socket(type=socket.SOCK_DGRAM) as upstream:
        folder = Path(work)
        subprocess.run(['swiftc', '-swift-version', '6', '-D', 'LXPILOT_DNS_LOOPBACK_TEST',
                        Path(__file__).with_name('main.swift'), '-o', folder / 'LxGuardDNS'], check=True)
        upstream.bind(('127.0.0.1', 0))
        upstream.settimeout(1)
        subprocess.run(['/usr/bin/openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
                        '-keyout', 'key.pem', '-out', 'leaf.pem', '-days', '1', '-subj', '/CN=localhost'],
                       check=True, cwd=folder, stderr=subprocess.DEVNULL)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(folder / 'leaf.pem', folder / 'key.pem')
        der = ssl.PEM_cert_to_DER_cert((folder / 'leaf.pem').read_text())
        with http.server.ThreadingHTTPServer(('127.0.0.1', 0), API) as server:
            server.socket = ctx.wrap_socket(server.socket, server_side=True)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                exercise(folder, server, upstream, hashlib.sha256(der).hexdigest())
            finally:
                server.shutdown()


if __name__ == '__main__':
    run()
