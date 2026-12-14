"""Loopback test only. No router, route changes, capture or privileged operation."""
import contextlib
import ipaddress
import socket
import threading
from concurrent.futures import ThreadPoolExecutor

from handoff import Observer, require, verify_capture


class LocalObserver(Observer):
    def verify(self):
        require(all(target.is_loopback for target in self.targets), 'Expected only loopback')


def once(listener, hold):
    if listener.type == socket.SOCK_STREAM:
        with listener.accept()[0] as peer:
            peer.settimeout(3)
            peer.sendall(peer.recv(256))
            hold.wait(3)
    else:
        data, address = listener.recvfrom(256)
        listener.sendto(data, address)


def test_echo():
    with contextlib.ExitStack() as stack:
        pool = stack.enter_context(ThreadPoolExecutor(4))
        hold = threading.Event()
        targets = [ipaddress.ip_address('127.0.0.1'), ipaddress.ip_address('::1')]
        port = 0
        tasks = []
        for ip in targets:
            for kind in (socket.SOCK_DGRAM, socket.SOCK_STREAM):
                sock = stack.enter_context(socket.socket(socket.AF_INET if ip.version == 4 else socket.AF_INET6, kind))
                sock.bind((str(ip), port))
                sock.settimeout(4)
                port = sock.getsockname()[1]
                if kind == socket.SOCK_STREAM:
                    sock.listen()
                tasks.append(pool.submit(once, sock, hold))
        monitor = LocalObserver(None, *targets, port)
        try:
            monitor.connect(stack)
            require(monitor.receive(.1, 'blocked') == 0, 'False echo')
        finally:
            hold.set()
        for task in tasks:
            task.result()


if __name__ == '__main__':
    test_echo()
    verify_capture('baseline=8 final=8\n0 packets dropped by kernel')
    for bad in ['baseline=8 final=9\n0 packets dropped by kernel',
                'baseline=8 final=8\nCapture incomplete', 'baseline=8 final=8\n1 packet dropped by kernel']:
        try:
            verify_capture(bad)
        except RuntimeError:
            continue
        raise AssertionError('Invalid capture accepted')
    print('PASS: independent echo client and capture checks')
