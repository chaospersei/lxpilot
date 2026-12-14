"""One fixed public DNS endpoint over its existing en0 route, no routing or DNS changes."""
import contextlib
import pathlib
import secrets
import socket
import struct
import subprocess
import sys
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from live import ROOT, AUTH, https

TARGET = ('77.88.8.8', 53)
QUESTION = b'\x07example\x03org\0\0\1\0\1'

def check_route():
    output = subprocess.check_output(['/sbin/route', '-n', 'get', TARGET[0]], text=True)
    if 'interface: en0' not in map(str.strip, output.splitlines()):
        raise RuntimeError('No direct route via en0')

def read_exact(sock, count):
    buf = bytearray()
    while len(buf) < count:
        chunk = sock.recv(count - len(buf))
        if not chunk:
            raise ConnectionError('DNS server closed TCP connection')
        buf.extend(chunk)
    return bytes(buf)

def query(sock, ident, timeout):
    tcp = sock.type == socket.SOCK_STREAM
    data = struct.pack('!HHHHHH', ident, 256, 1, 0, 0, 0) + QUESTION
    sock.settimeout(timeout)
    sock.sendall((struct.pack('!H', len(data)) if tcp else b'') + data)
    end = time.monotonic() + timeout
    late = []
    while time.monotonic() < end:
        sock.settimeout(max(.001, end - time.monotonic()))
        try:
            if tcp:
                size = int.from_bytes(read_exact(sock, 2), 'big')
                packet = read_exact(sock, size)
            else:
                packet = sock.recv(4096)
        except TimeoutError:
            return False, late
        reply, flags, questions, answers, _, _ = struct.unpack('!HHHHHH', packet[:12])
        if not (flags & 0x8000 and not flags & 15 and questions == 1 and answers
                and packet[12:12+len(QUESTION)].lower() == QUESTION):
            raise ValueError('Invalid DNS answer')
        if reply == ident:
            return True, late
        late.append(reply)
    return False, late

def run(stack, live):
    check_route()
    pairs = {}
    for mode in ('keep', 'plain'):
        for proto, kind in [('tcp', socket.SOCK_STREAM), ('udp', socket.SOCK_DGRAM)]:
            sock = stack.enter_context(socket.socket(socket.AF_INET, kind))
            sock.bind(('0.0.0.0', 0))
            sock.settimeout(1.5)
            pairs[proto+'-'+mode] = sock
    ports = [s.getsockname()[1] for s in pairs.values()]
    if min(ports) < 49152:
        sys.exit('Only ephemeral ports allowed')
    pool = stack.enter_context(ThreadPoolExecutor(5))
    base = secrets.randbelow(65533)
    def sample(step, timeout):
        check_route()
        tasks = {k: pool.submit(query, s, base+step, timeout) for k, s in pairs.items()}
        results = {k: task.result() for k, task in tasks.items()}
        print(('Warm', 'Test', 'Recovery')[step], {k: v[0] for k,v in results.items()}, flush=True)
        for k, (_, late) in results.items():
            if base+1 in late:
                print(k, 'delayed test response received')
        return [v[0] for v in results.values()]

    job = None
    def wait_for(phase):
        while live and not (directory/phase).exists():
            if job.poll() is not None:
                raise RuntimeError('Stopped before '+phase)
            time.sleep(.025)
    if live:
        if https() != '200':
            sys.exit('HTTPS baseline failed')
        name = uuid.uuid4().hex[:16]
        directory = pathlib.Path('/private/tmp/lxp'+name)
        print('HTTPS before: 200. Reserved ports:', ports, flush=True)
        job = subprocess.Popen(['/usr/bin/osascript', '-e', AUTH, ROOT, name, 'dns', *map(str, ports)])
    try:
        wait_for('warm')
        for s in pairs.values():
            s.connect(TARGET)
        if not all(sample(0, 1)) or (live and (directory/'active').exists()):
            raise RuntimeError('Warm-up failed')
        wait_for('active')
        web = pool.submit(https)
        during = sample(1, 1.3)
        print('HTTPS during:', web.result(), flush=True)
        if live and not (directory/'active').exists():
            raise RuntimeError('Test exceeded active window')
    finally:
        if job:
            code = job.wait()
            print('HTTPS after:', https(), flush=True)
            if code:
                sys.exit('PF check failed: '+str(code))
    if not all(sample(2, 10)):
        sys.exit('Not all connections recovered')
    if during != [True, True, not live, not live]:
        sys.exit('Unexpected delivery pattern')

if __name__ == '__main__':
    if sys.argv[1:] not in (['--live'], ['--control']):
        sys.exit('Use --control or --live')
    subprocess.run(['/bin/sh', '-n', '-c', ROOT], check=True)
    with contextlib.ExitStack() as stack:
        run(stack, sys.argv[1] == '--live')
