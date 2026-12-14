"""One real, bounded TUN session. Uses only documentation addresses and a loopback SOCKS echo."""
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import time
import uuid

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / 'GuardProbe' / 'PF'))
from live import AUTH, https
from selective import ask, require, resolver_present, socks_server

ROOT = Path('/private/var/run/lxpilot-guard')
FIXTURES = Path(os.environ['LXPILOT_GUARD_FIXTURES'])
TARGETS = ['198.19.0.2', '192.0.2.91']
CORE = '/Library/PrivilegedHelperTools/sing-box-lxd'

def route(ip):
    result = subprocess.check_output(['/sbin/route','-n','get',ip], text=True)
    return re.search(r'interface: (\w+)', result)[1]

def state():
    try:
        return (ROOT/'state').read_text().strip()
    except FileNotFoundError:
        return None

def wait_for(job, phase):
    while job.poll() is None:
        if state() == phase:
            print('Observed', phase, flush=True)
            return
        time.sleep(.1)
    raise RuntimeError('Service stopped before ' + phase)

def tunnel(listener, name, dnsport):
    device = (ROOT/'device').read_text().strip()
    require(device.startswith('utun') and all(route(ip) == device for ip in TARGETS), 'Wrong TUN route')
    require(ask(dnsport,name,1) == TARGETS[0], 'Unexpected FakeIP')
    for _ in range(25):
        if resolver_present(name):
            break
        time.sleep(.1)
    require(resolver_present(name) and socket.gethostbyname(name) == TARGETS[0], 'System DNS mismatch')
    for ip, expected in zip(TARGETS, [name, TARGETS[1]]):
        with concurrent.futures.ThreadPoolExecutor(1) as pool:
            result = pool.submit(socks_server, listener, expected)
            with socket.create_connection((ip,443), timeout=3) as client:
                client.sendall(b'G')
                require(client.recv(1) == b'Y','Missing echo')
            result.result()
    require(https() == '200', 'Internet unavailable')
    print(device,'real TUN, SOCKS name and IP confirmed, HTTPS 200', flush=True)

def blocked(name, port):
    fresh = 'uncached.' + name
    require(ask(port,fresh,1) is None and ask(port,fresh,28,True) is None, 'DNS fallback')
    try:
        socket.gethostbyname(fresh)
    except socket.gaierror as err:
        require(err.errno in (socket.EAI_NONAME,socket.EAI_NODATA), str(err))
    else:
        raise RuntimeError('Name resolved without core')
    for ip in TARGETS:
        require(state() == 'blocked', 'Block window elapsed')
        with socket.socket(type=socket.SOCK_DGRAM) as udp, socket.socket() as tcp:
            tcp.settimeout(.4)
            try:
                udp.sendto(b'G', (ip,54987))
            except PermissionError:
                pass
            require(tcp.connect_ex((ip,54987)) != 0, 'TCP bypass')
    require(https() == '200', 'Internet unavailable after SIGKILL')
    print('Fresh protected name: NODATA; TCP/UDP sent to counters; HTTPS 200', flush=True)

def stage(folder, name, socks, upstream):
    template = FIXTURES/'probe'
    for key in ['config.json','policy.json','domains','targets','closed','open']:
        (folder/key).write_bytes((template/key).read_bytes().replace(b'service.private.lxp.test',name.encode()))
    cfg = json.loads((folder/'config.json').read_text())
    tun, dns = cfg['inbounds']
    require(tun['auto_route'] is False and tun['dns_mode']=='disabled' and tun['address']==['172.31.253.1/30'], 'Unexpected TUN')
    require(cfg['outbounds']==[dict(server='127.0.0.1', server_port=29572, tag='vpn',type='socks')], 'Unexpected outbound')
    require(set(cfg)=={'dns','experimental','inbounds','log','outbounds','route'}, 'Unexpected fields')
    require(dns['listen']=='127.0.0.1' and cfg['experimental']['cache_file']['path']=='guard.db','Unsafe fixture')
    cfg['outbounds'][0]['server_port']=socks
    dns['listen_port']=upstream
    (folder/'config.json').write_text(json.dumps(cfg))
    shutil.copyfile(FIXTURES/'LxGuardDNS',folder/'LxGuardDNS')
    shutil.copyfile(HERE/'controller.sh',folder/'controller')
    for key, cond in [('closed',''), ('open',' on ! utun4294967295')]:
        rules = (folder/key).read_text().splitlines()
        require(sorted(rules)==sorted('block drop out quick'+cond+' inet from any to '+ip+'/32' for ip in TARGETS),'Unexpected PF rules')
    subprocess.run([CORE,'check','-c','config.json'],cwd=folder,check=True)
    return [hashlib.sha256((folder/key).read_bytes()).hexdigest() for key in
            ['controller','LxGuardDNS','config.json','policy.json','domains','targets','closed','open']]

def main(live):
    nonce=uuid.uuid4().hex[:16]
    name=nonce+'.private.lxp.test'
    folder=Path('/private/tmp/lxp-plan-'+nonce)
    folder.mkdir(mode=0o700)
    try:
        with socket.socket() as listener:
            listener.bind(('127.0.0.1',0))
            listener.listen()
            listener.settimeout(4)
            with socket.socket() as a, socket.socket() as b:
                a.bind(('127.0.0.1',0))
                b.bind(('127.0.0.1',0))
                front,upstream=a.getsockname()[1],b.getsockname()[1]
            hashes=stage(folder,name,listener.getsockname()[1],upstream)
            if not live:
                print('Plan and core check passed')
                return
            require(not ROOT.exists() and not resolver_present(name) and https()=='200', 'Baseline failed')
            initial=[route(ip) for ip in TARGETS+['default','1.1.1.1']]
            print('Test',nonce,'initial interfaces',initial,'HTTPS 200',flush=True)
            job=subprocess.Popen(['/usr/bin/osascript','-e',AUTH,(HERE/'session.sh').read_text(),
                                  'probe',nonce,str(front),str(upstream),*hashes],stdout=subprocess.PIPE,text=True)
            try:
                wait_for(job,'active')
                tunnel(listener,name,front)
                wait_for(job,'blocked')
                blocked(name,front)
                wait_for(job,'active')
                tunnel(listener,name,front)
            finally:
                report=job.communicate()[0]
                print(report,flush=True)
                for _ in range(25):
                    if not resolver_present(name): break
                    time.sleep(.2)
                require(not ROOT.exists() and not resolver_present(name), 'Cleanup incomplete')
                require(initial==[route(ip) for ip in TARGETS+['default','1.1.1.1']], 'Route mismatch')
                require(https()=='200', 'Internet unavailable after rollback')
                print('Cleanup confirmed, routes restored, HTTPS 200',flush=True)
            counts=[int(x) for x in re.findall(r'Packets:\s*(\d+)',report)]
            require(job.returncode==0 and len(counts)==2 and min(counts)>=2,'PF verification failed')
            print('PASS: real TUN -> blocked -> real TUN -> rollback')
    finally:
        shutil.rmtree(folder)

if __name__=='__main__':
    require(sys.argv[1:] in (['--check'],['--live']), 'Specify --check or --live')
    main(sys.argv[1]=='--live')
