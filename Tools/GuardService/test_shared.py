"""Loopback-only test against an existing, running PF. Requires explicit --live."""
import argparse
import contextlib
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / 'GuardProbe' / 'PF'))
from live import AUTH, https, probe


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def listen(stack):
    pairs = []
    port = 0
    for family, host in [(socket.AF_INET, '127.0.0.1'), (socket.AF_INET6, '::1')]:
        tcp = stack.enter_context(socket.socket(family, socket.SOCK_STREAM))
        udp = stack.enter_context(socket.socket(family, socket.SOCK_DGRAM))
        tcp.bind((host, port))
        port = tcp.getsockname()[1]
        require(49152 <= port <= 65535, 'Not an ephemeral port')
        udp.bind((host, port))
        tcp.listen(5)
        udp.settimeout(.35)
        tcp.settimeout(.35)
        pairs.append((tcp, udp))
    return pairs, port


def sample(pairs):
    return [v for pair in pairs for v in probe(pair)]


def program():
    source = (HERE / 'controller.sh').read_text()
    load = source[source.index('own_rules() {'):source.index('# Only used to invalidate')]
    return (HERE / 'filter.sh').read_text() + '\n' + load + '\n' + (HERE / 'shared_probe.sh').read_text()


def run(live):
    with contextlib.ExitStack() as stack:
        pairs, port = listen(stack)
        require(all(sample(pairs)), 'Missing initial loopback deliveries')
        print('Baseline TCP/UDP IPv4/IPv6: 4/4, one temporary port', port, flush=True)
        subprocess.run(['/bin/sh', '-n'], input=program(), text=True, check=True)
        if not live:
            return
        require(https() == '200', 'Baseline HTTPS failed')
        name = secrets.token_hex(8)
        directory = Path('/private/var/run/lxp-shared-' + name)
        require(not directory.exists(), 'Refusing existing directory')
        job = subprocess.Popen(['/usr/bin/osascript', '-e', AUTH, program(), name, str(port)],
                               text=True, stdout=subprocess.PIPE)
        try:
            while not (directory / 'active').exists():
                require(job.poll() is None, 'Probe stopped before activation')
                time.sleep(.04)
            blocked = sample(pairs)
            print('Delivered during block:', blocked, flush=True)
            require(not any(blocked), 'A loopback marker was delivered')
            require(https() == '200' and not (directory / 'done').exists(), 'Active HTTPS check failed')
            print('HTTPS before/during: 200, waiting for independent rollback', flush=True)
        finally:
            result = job.communicate(timeout=28)[0]
            print(result, flush=True)
            require(not directory.exists(), 'Cleanup did not finish')
            require(all(sample(pairs)), 'Local deliveries not restored')
            require(https() == '200', 'HTTPS failed after cleanup')
            print('Restored TCP/UDP IPv4/IPv6: 4/4, HTTPS after: 200', flush=True)
        require(job.returncode == 0 and 'PASS: watchdog' in result, 'Rollback not verified')
        counts = result.split('Counters ')[1].splitlines()[0].split()
        require(len(counts) == 4 and min(map(int, counts)) > 0, 'Missing PF evidence')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--live', action='store_true')
    run(parser.parse_args().live)
