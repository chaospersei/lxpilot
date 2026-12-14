"""Private debug build, loopback only. No router, real secrets or changes to network settings."""
import hashlib
import http.server
from pathlib import Path
import ssl
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
BUILD = ROOT / '.build/debug'
SYSTEM = ROOT / 'Sources/LxPilot/System'
received = []
path = '/api/lxpilot/guard'
cases = [200, 302, 401, 403, 404, 500, 200, 200, 'timeout']
body = (b'{"api_version":1,"revision":"0123456789abcdef","available":true,"tun_running":true,'
        b'"interface":"tun0","addresses":["192.0.2.0/24"],"fakeip":false,"dns_managed":false,"domains":[]}')

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        index = len(received)
        received.append((self.path, self.headers.get_all('Authorization'), self.headers.get('Cookie')))
        status = cases[index] if index < len(cases) else 500
        if status == 'timeout':
            time.sleep(4)
            return
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Set-Cookie', 'unrelated=test')
        if status == 302:
            self.send_header('Location', '/wrong')
        if status == 401:
            self.send_header('WWW-Authenticate', 'Bearer')
        self.end_headers()
        if status == 200:
            payload = body
            if index == 6:
                payload = body.replace(b'api_version":1', b'api_version":2')
            if index == 7:
                payload = body + b' ' * 131072
            self.wfile.write(payload)

with tempfile.TemporaryDirectory() as work, http.server.HTTPServer(('127.0.0.1', 0), Handler) as server:
    folder = Path(work)
    subprocess.run(['/usr/bin/openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
                    '-keyout', 'key.pem', '-out', 'leaf.pem', '-days', '1', '-subj', '/CN=localhost'],
                   check=True, cwd=folder, stderr=subprocess.DEVNULL)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(folder / 'leaf.pem', folder / 'key.pem')
    server.socket = ctx.wrap_socket(server.socket, server_side=True)
    der = ssl.PEM_cert_to_DER_cert((folder / 'leaf.pem').read_text())
    pin = hashlib.sha256(der).hexdigest()
    # Only the host changes. Use the actual path and transport from the client.
    check = (SYSTEM / 'VPNOnlyHomeCheck.swift').read_text()
    assert check.count('router.url') == 2
    url = f'URL(string: "https://127.0.0.1:{server.server_port}" + router.url.path)!'
    (folder / 'Check.swift').write_text(check.replace('router.url', url))
    (folder / 'main.swift').write_text('''import Foundation
import LxPilotCore
let policy = try VPNOnlyPolicy(addresses: ["192.0.2.1"])
let expected: [VPNOnlyHome.Status] = [.unauthorized, .unreachable, .matches("0123456789abcdef"),
                                     .invalid, .unauthorized, .unauthorized, .unsupportedAPI, .invalid,
                                     .unsupportedAPI, .invalid, .timedOut]
for (index, want) in expected.enumerated() {
    let pin = index == 1 ? String(repeating: "0", count: 64) : CommandLine.arguments[1]
    let router = VPNOnlyHome(gateway: "10.0.0.1", port: "443", fingerprint: pin)!
    let token = index == 0 ? "" : String(repeating: "a", count: 64)
    let result: VPNOnlyHome.Status
    do {
        let snapshot = try await VPNOnlyHomeCheck.fetch(router, token: token)
        let preview = try VPNOnlyImport(snapshot: snapshot, local: policy)
        guard preview.additions == ["192.0.2.0/24"] else { exit(2) }
        result = snapshot.assess(policy)
    } catch let status as VPNOnlyHome.Status { result = status }
    if result != want { print(index, result); exit(1) }
}
''')
    subprocess.run(['swiftc', '-swift-version', '6', '-DLXPILOT_PRIVATE', '-package-name', 'lxpilot',
                    '-I', BUILD, '-L', BUILD, '-lLxPilotCore', SYSTEM / 'Shell.swift', 'Check.swift',
                    'main.swift', '-o', 'check'], check=True, cwd=folder)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        subprocess.run(['./check', pin], check=True, cwd=folder, timeout=30)
        assert received == [(path, ['Bearer ' + 'a' * 64], None)] * len(cases)
        print('PASS: TLS pin, bearer only, no cookie, import, coverage, redirects, auth failures, version, size and timeout')
    finally:
        server.shutdown()
