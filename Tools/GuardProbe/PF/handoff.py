"""Private lab. An independent LAN echo service must already be running on the specified port."""
import argparse
import contextlib
import ipaddress
from pathlib import Path
import re
import secrets
import select
import socket
import struct
import subprocess
import time

from live import AUTH, https

HERE = Path(__file__).resolve().parent


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def route(destination='default'):
    proc = subprocess.run(['/sbin/route', '-n', 'get', *(['-inet6'] if ':' in destination else []), destination], text=True,
                          capture_output=True, timeout=2)
    return dict(re.findall(r'^\s*(interface|gateway): (\S+)', proc.stdout, re.M))


def local(target):
    with socket.socket(target.version == 4 and socket.AF_INET or socket.AF_INET6, socket.SOCK_DGRAM) as s:
        s.connect((str(target), 53))  # determine source, no DNS packet
        return ipaddress.ip_address(s.getsockname()[0])


def report(*args):
    print(*args, flush=True)


def control_https():
    try:
        return https() == '200'
    except subprocess.SubprocessError:
        return False


class Observer:
    def __init__(self, gateway, ipv4, ipv6, port):
        self.gateway = gateway
        self.targets = [ipv4, ipv6]
        self.port = port
        self.nonce = secrets.token_hex(8)

    def verify(self):
        require(route().get('gateway') == str(self.gateway), 'Not on the home gateway')
        for target in self.targets:
            require(route(str(target)).get('interface') == 'en0', 'Expected direct LAN path via en0')

    def label(self, marker, family, proto):
        return f'{self.nonce}-{marker}-{family}-{proto}\n'.encode()

    def connect(self, stack):
        self.verify()
        self.flows = {}
        for ip in self.targets:
            source = local(ip)
            v = ip.version
            for proto, kind in [('tcp', socket.SOCK_STREAM), ('udp', socket.SOCK_DGRAM)]:
                sock = stack.enter_context(socket.socket(socket.AF_INET if v == 4 else socket.AF_INET6, kind))
                sock.bind((str(source), 0))
                sock.settimeout(3)
                if proto == 'tcp':
                    sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
                self.flows[v, proto] = sock, (str(ip), self.port)
                sock.connect((str(ip), self.port))
        self.send('before')
        require(self.receive(1.0, 'before') == 4, 'Incomplete baseline from echo service')
        report('LAN service echoed 4/4 markers (TCP4 UDP4 TCP6 UDP6)')

    def send(self, marker):
        for (v, proto), (sock, _) in self.flows.items():
            try:
                sock.sendall(self.label(marker, v, proto))
            except PermissionError:
                if marker != 'blocked':
                    raise

    def receive(self, seconds, marker):
        deadline = time.monotonic() + seconds
        expected = {sock: self.label(marker, *key) for key, (sock, _) in self.flows.items()}
        while expected and time.monotonic() < deadline:
            ready, _, _ = select.select(list(expected), [], [], max(0, deadline - time.monotonic()))
            for sock in ready:
                chunk = sock.recv(256)
                require(chunk and expected[sock].startswith(chunk), 'Invalid echo or closed connection')
                expected[sock] = expected[sock][len(chunk):]
                if not expected[sock]:
                    del expected[sock]
        return len(self.flows) - len(expected)


def current_link():
    info = route()
    addr = subprocess.run(['/usr/sbin/ipconfig', 'getifaddr', 'en0'], text=True, capture_output=True, timeout=2)
    return info.get('gateway'), info.get('interface'), addr.stdout.strip()


def attempt(targets, port, nonce, index):
    # No interface binding, route changes or real protected destinations.
    for target in targets:
        family = socket.AF_INET if target.version == 4 else socket.AF_INET6
        for kind in (socket.SOCK_DGRAM, socket.SOCK_STREAM):
            with socket.socket(family, kind) as sock:
                sock.setblocking(False)
                address = str(target), port
                try:
                    if kind == socket.SOCK_STREAM:
                        sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
                        # Give the stack time to emit the SYN before disposing of the socket.
                        sock.settimeout(.04)
                        require(sock.connect_ex(address) != 0, 'Unexpected direct TCP connection')
                    else:
                        sock.sendto(f'{nonce}-{index}'.encode(), address)
                except OSError:
                    pass  # PF may reject the write synchronously. Check the actual counters below.


def verify_capture(output):
    capture = re.search(r'baseline=(\d+) final=(\d+)', output)
    drops = re.findall(r'(\d+) (?:packets? )?dropped by kernel', output)
    require(capture and capture[1] == capture[2] and int(capture[1]) >= 4
            and 'Capture interrupted' not in output and 'Capture incomplete' not in output
            and drops and all(int(n) == 0 for n in drops), 'Check capture before drawing conclusions')


def live(observer):
    tag = observer.nonce
    directory = Path('/private/var/run/lxph-' + tag)
    initial = current_link()
    require(initial[0] == str(observer.gateway) and initial[1] == 'en0', 'Unexpected initial link')
    report('Waiting for macOS authorization. Stay home until signalled.')
    program = (HERE / 'handoff.sh').read_text()
    job = subprocess.Popen(['/usr/bin/osascript', '-e', AUTH, program, tag, str(observer.port),
                            *map(str, observer.targets), str(observer.gateway)], stdout=subprocess.PIPE, text=True)
    def wait(phase):
        while not (directory / phase).exists():
            require(job.poll() is None, 'Controller stopped before ' + phase)
            time.sleep(.05)
    try:
        wait('prepare')
        with contextlib.ExitStack() as stack:
            observer.connect(stack)
            wait('active')
            start = time.monotonic()
            observer.send('blocked')
            count = observer.receive(1.2, 'blocked')
            report('Echoes while blocked:', count)
            require(count == 0, 'Previously open connections bypassed the block')
        require(control_https(), 'HTTPS failed after activation')
        report('READY TO SWITCH. HTTPS 200. Timer running.')
        previous = 'home'
        visits = set()
        next_check = 0
        rounds = {}
        snapshots = {}
        returned = False
        while job.poll() is None and (directory / 'active').exists():
            elapsed = time.monotonic() - start
            if elapsed >= 170:
                break
            if elapsed >= next_check:
                link = current_link()
                name = 'home' if link == initial else 'changed' if all(link) else 'offline'
                if name == 'home' and 'changed' in visits:
                    returned = True
                if returned and name == 'home':
                    name = 'returned'
                if name != previous:
                    report('Link', name, 'at', round(elapsed, 2), 'seconds. Gateway changed:', link[0] != initial[0])
                    previous = name
                if name != 'offline' and name not in visits:
                    visits.add(name)
                    report('Routes for markers', name, [route(str(ip)).get('interface') for ip in observer.targets])
                next_check = elapsed + .6
            if not (directory / 'active').exists() or time.monotonic() - start >= 170:
                break
            if previous != 'offline':
                attempt(observer.targets, observer.port, tag, sum(rounds.values()))
                rounds[previous] = rounds.get(previous, 0) + 1
                if rounds[previous] in (5, 50, 150, 300):
                    snapshots[previous] = control_https()
                    report('HTTPS', previous, snapshots[previous], 'round', rounds[previous])
            time.sleep(.18)
        report('Marker rounds', rounds, 'last HTTPS checks', snapshots)
    finally:
        output = job.communicate()[0]
        report(output)
        require(not directory.exists() and job.returncode == 0 and 'main rules unchanged' in output,
                'Verify rollback before another test')
        report('After cleanup, HTTPS:', control_https())
    counts = [int(x) for x in re.findall(r'Packets:\s*(\d+)', output)]
    require(len(counts) == 4 and min(counts) > 0, 'Incomplete PF evidence')
    verify_capture(output)
    require(rounds.get('changed', 0) > 0 and returned, 'Incomplete network transition')
    report('PASS: home -> changed -> home. No additional test packets observed on en0.')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('gateway', type=ipaddress.IPv4Address)
    parser.add_argument('echo_ipv4', type=ipaddress.IPv4Address)
    parser.add_argument('echo_ipv6', type=ipaddress.IPv6Address)
    parser.add_argument('echo_port', type=int)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--control', action='store_true')
    mode.add_argument('--live', action='store_true')
    args = parser.parse_args()
    private = [ipaddress.ip_network(cidr) for cidr in ('192.168.0.0/16', '172.16.0.0/12', '10.0.0.0/8')]
    require(49152 <= args.echo_port <= 65535 and args.echo_ipv6 in ipaddress.ip_network('fc00::/7')
            and args.gateway != args.echo_ipv4
            and all(any(ip in network for network in private) for ip in [args.gateway, args.echo_ipv4]),
            'Invalid home endpoint')
    require(route().get('gateway') == str(args.gateway) and control_https(), 'Home baseline failed')
    observer = Observer(args.gateway, args.echo_ipv4, args.echo_ipv6, args.echo_port)
    observer.verify()
    if args.control:
        with contextlib.ExitStack() as stack:
            observer.connect(stack)
        require(control_https(), 'HTTPS failed after control')
        report('Control passed, HTTPS 200 before and after')
    else:
        live(observer)


if __name__ == '__main__':
    main()
