"""Private integration probe. Only --live installs a temporary scoped macOS resolver and PF rules."""
import concurrent.futures
import re
import ipaddress
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import time
import uuid

from live import AUTH, ROOT, https

def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)

def ask(port, domain, kind, tcp=False):
    labels = b''.join(bytes([len(part)]) + part.encode() for part in domain.split('.'))
    request = struct.pack('!HHHHHH', 71, 256, 1, 0, 0, 0) + labels + struct.pack('!BHH', 0, kind, 1)
    with socket.socket(type=socket.SOCK_STREAM if tcp else socket.SOCK_DGRAM) as sock:
        sock.settimeout(1)
        sock.connect(('127.0.0.1', port))
        if tcp:
            sock.sendall(struct.pack('!H', len(request)) + request)
            with sock.makefile('rb') as stream:
                data = stream.read(struct.unpack('!H', stream.read(2))[0])
        else:
            sock.sendall(request)
            data = sock.recv(4096)
    ident, flags, questions, count = struct.unpack('!HHHH', data[:8])
    require(ident == 71 and flags & 15 == 0 and questions == 1, 'DNS failure')
    if not count:
        return None
    require(kind in (1, 28) and count == 1, 'Unexpected DNS answer')
    return str(ipaddress.ip_address(data[-(4 if kind == 1 else 16):]))

def socks_server(listener, expected):
    with listener.accept()[0] as peer, peer.makefile('rb') as stream:
        peer.settimeout(3)
        ver, n = stream.read(2)
        require(ver == 5 and 0 in stream.read(n), 'SOCKS negotiation')
        peer.sendall(b'\x05\x00')
        ver, cmd, _, kind = stream.read(4)
        require(ver == 5 and cmd == 1, 'SOCKS connect')
        target = stream.read(stream.read(1)[0]).decode() if kind == 3 else str(ipaddress.ip_address(stream.read(4 if kind == 1 else 16)))
        require(target == expected and stream.read(2) == b'\x01\xbb', 'Wrong destination: ' + target)
        peer.sendall(b'\x05\x00\x00\x01' + bytes(6))
        require(stream.read(1) == b'G', 'Missing marker')
        peer.sendall(b'Y')

def relay(port, address, listener, expected):
    with concurrent.futures.ThreadPoolExecutor(1) as pool:
        future = pool.submit(socks_server, listener, expected)
        with socket.create_connection(('127.0.0.1', port), 3) as client:
            client.sendall(b'\x05\x01\x00')
            require(client.recv(2) == b'\x05\x00', 'Inbound SOCKS negotiation')
            ip = ipaddress.ip_address(address)
            client.sendall(b'\x05\x01\x00' + bytes([1 if ip.version == 4 else 4]) + ip.packed + b'\x01\xbb')
            with client.makefile('rb') as stream:
                reply = stream.read(4)
                require(reply[:2] == b'\x05\x00', 'Inbound failed: ' + repr(reply))
                stream.read(6 if reply[3] == 1 else 18)
                client.sendall(b'G')
                require(stream.read(1) == b'Y', 'Missing echo')
        future.result()

def stop(core):
    if core.poll() is None:
        core.terminate()
        try:
            core.wait(4)
        except subprocess.TimeoutExpired:
            core.kill()
            core.wait()

def run(line, live, helper=False):
    fixture = Path(os.environ['LXPILOT_GUARD_FIXTURES']) / ('guard-' + line + '.json')
    config = json.loads(fixture.read_text())
    tun, dns = config['inbounds']
    require(tun['type'] == 'tun' and dns['listen'] == '127.0.0.1', 'Unexpected fixture')
    name = uuid.uuid4().hex[:16]
    domain = name + '.private.lxp.test'
    with tempfile.TemporaryDirectory() as work, socket.socket() as listener:
        listener.bind(('127.0.0.1', 0))
        listener.listen()
        listener.settimeout(4)
        config['outbounds'][0]['server_port'] = listener.getsockname()[1]
        with socket.socket() as mixed, socket.socket() as service:
            mixed.bind(('127.0.0.1', 0))
            service.bind(('127.0.0.1', 0))
            port = mixed.getsockname()[1]
            dns['listen_port'] = service.getsockname()[1]
        # Replace the TUN with a loopback test inlet. Preserve the routing and DNS policy.
        config['inbounds'][0] = dict(type='mixed', tag=tun['tag'], listen='127.0.0.1', listen_port=port)
        Path(work, 'config.json').write_text(json.dumps(config))
        with open(Path(work, 'log'), 'w+') as log:
            core = subprocess.Popen([os.environ['LXPILOT_TEST_CORE_' + line], 'run', '-c', 'config.json'],
                                    cwd=work, stdout=log, stderr=log)
            try:
                dnsport = dns['listen_port']
                for _ in range(50):
                    if core.poll() is not None:
                        raise RuntimeError('Test core exited')
                    try:
                        a = ask(dnsport, domain, 1)
                        break
                    except OSError:
                        time.sleep(.1)
                else:
                    raise RuntimeError('DNS not ready')
                aaaa = ask(dnsport, domain, 28, True)
                for ip, subnet in zip((a, aaaa), tun['route_address'][-2:]):
                    require(ipaddress.ip_address(ip) in ipaddress.ip_network(subnet), 'Wrong pool')
                for kind in (64, 65):
                    require(ask(dnsport, domain, kind) is None, 'Address hint')
                require(ask(dnsport, 'other.test', 1) is None, 'Dedicated DNS fell back')
                for ip in (a, aaaa, '192.0.2.91'):
                    relay(port, ip, listener, domain if ip != '192.0.2.91' else ip)
                print(line, 'DNS A/AAAA UDP/TCP, SVCB/HTTPS empty, original SOCKS destinations OK', a, aaaa, flush=True)
                if helper:
                    sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'GuardDNS'))
                    from probe import agent
                    with agent(name, domain, dnsport, ask, live) as (port, audit, alive):
                        require(ask(port, domain, 1) == a and ask(port, domain, 28, True) == aaaa, 'Wrong helper answer')
                        for kind in (64, 65):
                            require(ask(port, domain, kind) is None, 'Unexpected hints')
                        require(ask(port, 'x' + domain, 1) is None, 'Suffix boundary')
                        if live:
                            system_probe(name, port, core, domain, a, audit)
                        else:
                            kill_and_check(core, port, domain)
                        require(alive(), 'Helper changed PID or exited')
                        print('Same helper survived SIGKILL of test core', flush=True)
                elif live:
                    system_probe(name, dnsport, core, domain, a)
            except Exception:
                log.seek(0)
                print(log.read()[-1800:])
                raise
            finally:
                stop(core)

def live_script():
    # Keep the existing lab preflight and reject every argument shape except this probe.
    preflight, separator, _ = ROOT.partition('rules="block drop out quick on lo0')
    require(separator and 'inspect -sn' in preflight, 'Shared preflight changed')
    script = 'set -eu\n[ "$#" = 3 ] || exit 2\ndnsport=$3\nset -- "$1" "$2"\n' + preflight
    script += Path(__file__).with_suffix('.sh').read_text()
    subprocess.run(['/bin/sh', '-n', '-c', script], check=True)
    return script

def resolver_present(domain):
    return domain in subprocess.check_output(['/usr/sbin/scutil', '--dns'], text=True)

def kill_and_check(core, port, domain, audit=None):
    core.kill()
    require(core.wait(3) == -9, 'No SIGKILL confirmation')
    if audit:
        before = audit.stat().st_size
        try:
            socket.gethostbyname('uncached.' + domain)
        except socket.gaierror as err:
            require(err.errno in (socket.EAI_NONAME, socket.EAI_NODATA), str(err))
        else:
            raise RuntimeError('Fresh name unexpectedly resolved')
        require(audit.stat().st_size > before, 'System request did not reach helper')
        print('Fresh system name after SIGKILL: NODATA confirmed by DNS helper', flush=True)
    for kind, tcp in [(1,False), (28,True)]:
        require(ask(port, 'fresh.' + domain, kind, tcp) is None, 'Unexpected address after crash')

def system_probe(name, dnsport, core, domain, fake, audit=None):
    require(fake == '198.19.0.2' and not resolver_present(domain), 'Unexpected environment')
    require(https() == '200', 'Internet baseline failed')
    with socket.socket() as reservation:
        reservation.bind(('127.0.0.1', 0))
        port = reservation.getsockname()[1]
        require(port >= 49152, 'Not an ephemeral port')
        marker = Path('/private/tmp/lxp' + name + '/active')
        print('Baseline HTTPS 200. Probe', name, 'port', port, flush=True)
        job = subprocess.Popen(['/usr/bin/osascript', '-e', AUTH, live_script(), name, str(port), str(dnsport)],
                               stdout=subprocess.PIPE, text=True)
        try:
            while not marker.exists() and job.poll() is None:
                time.sleep(.05)
            require(marker.exists(), 'No active probe')
            start = time.monotonic()
            while not resolver_present(domain) and time.monotonic() - start < 4:
                time.sleep(.15)
            require(resolver_present(domain), 'Scoped resolver not visible')
            actual = socket.gethostbyname(domain)
            require(actual == fake, 'Unexpected system DNS answer ' + actual)
            print('System resolver returned', actual, flush=True)
            for phase in ('running', 'stopped'):
                if phase == 'stopped':
                    if audit:
                        kill_and_check(core, dnsport, domain, audit)
                    else:
                        stop(core)
                require(marker.exists() and time.monotonic() - start < 14, 'Probe deadline')
                for target in [fake, '192.0.2.91']:
                    with socket.socket(type=socket.SOCK_DGRAM) as udp, socket.socket() as tcp:
                        tcp.settimeout(.35)
                        try:
                            udp.sendto(b'G', (target, port))
                        except PermissionError:
                            pass
                        require(tcp.connect_ex((target, port)) != 0, 'TCP reached destination')
                require(https() == '200', 'Internet check failed')
                print(phase, 'HTTPS 200', flush=True)
        finally:
            result = job.communicate()[0]
            print(result, flush=True)
            for _ in range(25):
                if not resolver_present(domain):
                    break
                time.sleep(.2)
            require(job.returncode == 0 and not marker.parent.exists() and not resolver_present(domain),
                    'Check cleanup')
            require(https() == '200', 'Failed HTTPS after rollback')
            print('After cleanup HTTPS 200', flush=True)
        counts = [int(x) for x in re.findall(r'Packets:\s*(\d+)', result)]
        require(len(counts) == 6 and min(counts[:4]) >= 2, 'Check PF counters: ' + str(counts))
        print('PASS: protected IPv4 and FakeIP packets hit PF before and after core shutdown')

if __name__ == '__main__':
    require(sys.argv[1:] in (['--local'], ['--live'], ['--local','--dns'], ['--live','--dns']), 'Specify --local or --live [--dns]')
    run('114', False, '--dns' in sys.argv)
    run('115', sys.argv[1] == '--live', '--dns' in sys.argv)
