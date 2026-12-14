"""Loopback A/B test. Unprivileged clients, fixed privileged program shared with live.py."""
import contextlib
import pathlib
import select
import socket
import subprocess
import sys
import time
import uuid
from concurrent.futures import ThreadPoolExecutor

from live import ROOT, AUTH, https

def run(stack, live):
    listeners, flows, keep_ports = {}, {}, []
    port = 0
    for host, family in [('127.0.0.1', socket.AF_INET), ('::1', socket.AF_INET6)]:
        for proto, kind in [('tcp', socket.SOCK_STREAM), ('udp', socket.SOCK_DGRAM)]:
            label = proto + ('4' if family == socket.AF_INET else '6')
            listener = stack.enter_context(socket.socket(family, kind))
            listener.bind((host, port))
            listener.settimeout(1)
            port = listener.getsockname()[1]
            if kind == socket.SOCK_STREAM:
                listener.listen(4)
            listeners[label] = listener
            for state in ['keep', 'plain']:
                client = stack.enter_context(socket.socket(family, kind))
                client.bind((host, 0))
                client.settimeout(1)
                flows[label + '-' + state] = client
                if state == 'keep':
                    keep_ports.append(client.getsockname()[1])
    if min([port] + keep_ports) < 49152:
        sys.exit('Expected ephemeral ports only')
    readers, senders = {}, {}
    received = {key: bytearray() for key in flows}

    def open_flows():
        for key, client in flows.items():
            listener = listeners[key.split('-')[0]]
            client.connect(listener.getsockname())
            if key.startswith('tcp'):
                peer, addr = listener.accept()
                stack.enter_context(peer)
                if addr != client.getsockname():
                    raise RuntimeError('Unexpected peer')
                readers[peer] = key
            else:
                readers[listener] = None
                senders[listener, client.getsockname()] = key

    def send(mark):
        for client in flows.values():
            client.sendall(mark)

    def collect(seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            ready, _, _ = select.select(list(readers), [], [], max(0, end - time.monotonic()))
            for sock in ready:
                key = readers[sock]
                if key is None:
                    data, addr = sock.recvfrom(1024)
                    key = senders[sock, addr]
                else:
                    data = sock.recv(1024)
                if not data:
                    raise RuntimeError('Connection closed')
                received[key].extend(data)

    def wait_marker(phase):
        while live and not (directory / phase).exists():
            if job.poll() is not None:
                raise RuntimeError('Stopped before ' + phase)
            time.sleep(.025)

    name = uuid.uuid4().hex[:16]
    directory = pathlib.Path('/private/tmp/lxp' + name)
    print('Local port', port, 'keep sources', keep_ports, flush=True)
    job = None
    if live:
        if https() != '200':
            sys.exit('Baseline HTTPS failed')
        print('HTTPS before: 200', flush=True)
        job = subprocess.Popen(['/usr/bin/osascript', '-e', AUTH, ROOT, name, str(port), *map(str, keep_ports)])
    try:
        wait_marker('warm')
        open_flows()
        send(b'A')
        collect(.25)
        if any(data != b'A' for data in received.values()) or (live and (directory / 'active').exists()):
            raise RuntimeError('Warm-up failed')
        print('Before block: 8/8 established and delivering', flush=True)
        wait_marker('active')
        with ThreadPoolExecutor(1) as pool:
            if live:
                web = pool.submit(https)
            for _ in range(10):
                send(b'B')
                collect(.18)
            collect(.35)
            during = {k: v.count(b'B') for k, v in received.items()}
            if live and not (directory / 'active').exists():
                raise RuntimeError('Block window exceeded')
            print('During:', during, flush=True)
            if live:
                print('HTTPS during:', web.result(), flush=True)
    finally:
        if job is not None:
            code = job.wait()
            print('HTTPS after:', https(), flush=True)
            if code:
                sys.exit('PF check failed: ' + str(code))
    send(b'C')
    for _ in range(60):
        collect(.25)
        if all(b'C' in v for v in received.values()):
            break
    print('Delayed B:', {k: v.count(b'B') - during[k] for k, v in received.items()})
    print('After: recovered', sum(b'C' in v for v in received.values()), '/ 8')
    if not all(b'C' in v for v in received.values()):
        sys.exit('Incomplete recovery')
    if not live and any(n != 10 for n in during.values()):
        sys.exit('Control unsuccessful')

if __name__ == '__main__':
    if sys.argv[1:] not in (['--live'], ['--control']):
        sys.exit('Use --control (no PF) or --live (one PF lease)')
    subprocess.run(['/bin/sh', '-n', '-c', ROOT], check=True)
    with contextlib.ExitStack() as stack:
        run(stack, sys.argv[1] == '--live')
