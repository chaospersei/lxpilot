"""Ephemeral launch agent with a private JSON policy; never installed at login."""
import contextlib
import json
import os
from pathlib import Path
import plistlib
import re
import socket
import subprocess
import sys
import tempfile
import time

def job_pid(target):
    result = subprocess.run(['/bin/launchctl', 'print', target], capture_output=True, text=True)
    match = re.search(r'^\s*pid = (\d+)', result.stdout, re.M)
    return int(match[1]) if match else None

@contextlib.contextmanager
def agent(name, domain, upstream, ask, system):
    binary = Path(os.environ['LXPILOT_GUARD_FIXTURES']) / 'LxGuardDNS'
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        policy = root / 'policy.json'
        policy.write_text(json.dumps({'domains': [domain], 'addresses': []}))
        with socket.socket() as reservation:
            reservation.bind(('127.0.0.1', 0))
            port = reservation.getsockname()[1]
        args = [str(binary), str(port), str(upstream), str(policy)]
        label = 'local.lxpilot.dns.' + name
        gui = 'gui/' + str(os.getuid())
        target = gui + '/' + label
        log = root / 'audit'
        log.touch()
        if system:
            plist = root / (label + '.plist')
            plist.write_bytes(plistlib.dumps(dict(Label=label, ProgramArguments=args, RunAtLoad=True,
                KeepAlive=True, StandardOutPath=str(log), EnvironmentVariables={'LXPILOT_DNS_PROBE':'1'})))
            # A separate unprivileged process unloads only this nonce-labelled job if the driver dies.
            watchdog = subprocess.Popen([sys.executable, '-c', """
import subprocess, sys
if sys.stdin.buffer.read(1) != b'1':
    subprocess.run(['/bin/launchctl','bootout',sys.argv[1]], capture_output=True)
""", target], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
            try:
                subprocess.run(['/bin/launchctl','bootstrap',gui,str(plist)], check=True)
            except BaseException:
                watchdog.communicate(b'1')
                raise
        else:
            process = subprocess.Popen(args)
        try:
            for _ in range(60):
                try:
                    if ask(port, domain, 1):
                        break
                except OSError:
                    pass
                time.sleep(.1)
            else:
                raise RuntimeError('DNS helper did not become ready')
            pid = job_pid(target) if system else process.pid
            if not pid:
                raise RuntimeError('DNS process missing')
            print('DNS helper ready', pid, 'launchd' if system else 'local', flush=True)
            yield port, log, lambda: job_pid(target) == pid if system else process.poll() is None
        finally:
            if system:
                try:
                    subprocess.run(['/bin/launchctl', 'bootout', target], check=True)
                finally:
                    watchdog.communicate()
                for _ in range(30):
                    if subprocess.run(['/bin/launchctl','print',target],capture_output=True).returncode == 113:
                        break
                    time.sleep(.1)
                else:
                    raise RuntimeError('Could not verify DNS job removal')
                print('Temporary DNS agent removed', flush=True)
            else:
                process.terminate()
                process.wait(timeout=3)
