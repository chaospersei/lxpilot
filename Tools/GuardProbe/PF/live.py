"""One-shot macOS loopback experiment. Never load a main ruleset or disable PF globally."""
import concurrent.futures
import contextlib
import pathlib
import socket
import subprocess
import sys
import time
import uuid

# Pass the script by value. No privileged execution of a writable script file.
ROOT = r'''
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
umask 077
pf=/sbin/pfctl
name=$1
port=$2
device=lo0
crash=no
if [ "$#" = 3 ] && { [ "$3" = crash ] || [ "$3" = restart ]; }; then
    crash=$3
    set -- "$name" "$port"
fi
if [ "$port" = dns ]; then
    [ "$#" = 6 ] || exit 2
    device=en0
    port=$3
fi
case "$name" in ''|*[!0-9a-f]*) exit 2;; esac
case "$port" in ''|*[!0-9]*) exit 2;; esac
[ "$port" -ge 49152 ] && [ "$port" -le 65535 ] || exit 2
warm=""
if [ -n "${3:-}" ]; then
    [ "$#" = 6 ] || exit 2
    for src in "$3" "$4" "$5" "$6"; do
        case "$src" in ''|*[!0-9]*) exit 2;; esac
        [ "$src" -ge 49152 ] && [ "$src" -le 65535 ] || exit 2
    done
    tcp="flags S/SA keep state (tcp.established 12, tcp.closing 4, tcp.finwait 4, tcp.closed 4)"
    udp="keep state (udp.first 12, udp.single 12, udp.multiple 12)"
    warm="pass out quick on lo0 inet proto tcp from 127.0.0.1 port $3 to 127.0.0.1 port $port $tcp
pass out quick on lo0 inet proto udp from 127.0.0.1 port $4 to 127.0.0.1 port $port $udp
pass out quick on lo0 inet6 proto tcp from ::1 port $5 to ::1 port $port $tcp
pass out quick on lo0 inet6 proto udp from ::1 port $6 to ::1 port $port $udp
pass out quick on lo0 inet proto { tcp udp } from 127.0.0.1 to 127.0.0.1 port $port no state
pass out quick on lo0 inet6 proto { tcp udp } from ::1 to ::1 port $port no state"
fi
a="com.apple/lxp$name"
dir="/private/tmp/lxp$name"
status() { "$pf" -s info | head -1; }
disabled() { case "$(status)" in 'Status: Disabled'*) return 0;; *) return 1;; esac; }
disabled || { echo "PF not disabled" >&2; exit 3; }
before=$("$pf" -sr)
printf '%s\n' "$before" | grep -Eq '^anchor "com.apple/\*" (all|out all)$' || exit 4
inspect() {
    content=$("$pf" -a '*' "$1")
    if printf '%s\n' "$content" | grep -Ev '^[[:space:]]*((scrub-|nat-|rdr-|dummynet-)?anchor "|[{}]|$)' | grep -q .; then
        echo "Unexpected rule in $1; aborting before activation." >&2
        exit 5
    fi
}
inspect -sr
inspect -sn
[ -z "$("$pf" -a "$a" -sr)" ] || exit 6
rules="block drop out quick on lo0 inet proto { tcp udp } from 127.0.0.1 to 127.0.0.1 port $port
block drop out quick on lo0 inet6 proto { tcp udp } from ::1 to ::1 port $port"
if [ "$device" = en0 ]; then
    route -n get 77.88.8.8 | grep -Eq 'interface: en0$' || exit 13
    warm="pass out quick on en0 inet proto tcp from any port $3 to 77.88.8.8 port 53 $tcp
pass out quick on en0 inet proto udp from any port $4 to 77.88.8.8 port 53 $udp
pass out quick on en0 inet proto tcp from any port $5 to 77.88.8.8 port 53 no state
pass out quick on en0 inet proto udp from any port $6 to 77.88.8.8 port 53 no state"
    rules="block drop out quick on en0 inet proto tcp from any port $3 to 77.88.8.8 port 53
block drop out quick on en0 inet proto udp from any port $4 to 77.88.8.8 port 53
block drop out quick on en0 inet proto tcp from any port $5 to 77.88.8.8 port 53
block drop out quick on en0 inet proto udp from any port $6 to 77.88.8.8 port 53"
fi
printf '%s\n' "$rules" | "$pf" -n -a "$a" -f - 2>/dev/null
if [ -n "$warm" ]; then
    printf '%s\n' "$warm" | "$pf" -n -a "$a" -f - 2>/dev/null
fi
mkdir -m 711 "$dir"
rollback() {
    "$pf" -a "$a" -F rules >/dev/null 2>&1 || :
    if [ -f "$dir/lease" ]; then
        token=$(awk '/Token/ {print $NF; exit}' "$dir/lease")
        case "$token" in ''|*[!0-9]*) echo "No numeric lease token" >&2; return 7;; esac
        "$pf" -X "$token" >/dev/null 2>&1 || return 8
        rm -f "$dir/lease"
    fi
    rmdir "$dir/active" "$dir/warm" "$dir/dead" "$dir/resumed" "$dir/done" 2>/dev/null || :
    rmdir "$dir" 2>/dev/null || :
}
# LAUNCHD_PROBE
control() {
if [ "$1" = resume ]; then
    # Adopt the surviving rules and lease. Leave the original watchdog in charge of expiry.
    for pass in 1 2 3 4 5 6; do
        status | grep -q '^Status: Enabled' || exit 18
        [ "$snapshot" = "$("$pf" -a "$a" -sr)" ] || exit 19
        [ "$lease" = "$(cat "$dir/lease")" ] || exit 20
        if [ "$pass" = 1 ]; then mv "$dir/dead" "$dir/resumed"; fi
        sleep 1
    done
    mv "$dir/resumed" "$dir/done"
    echo "Replacement verified original rules and lease six times"
    return 0
fi
trap rollback EXIT
trap 'exit 1' HUP INT TERM
# This watchdog cannot affect any later lease or any other anchor.
( trap - EXIT; trap '' HUP; sleep 14; if [ -d "$dir" ] && [ "$(stat -f %u "$dir")" = 0 ]; then rollback; fi ) </dev/null >/dev/null 2>&1 &
printf '%s\n' "${warm:-$rules}" | "$pf" -a "$a" -f - 2>/dev/null
count=4
if [ -n "$warm" ] && [ "$device" = lo0 ]; then count=8; fi
[ "$("$pf" -a "$a" -sr | grep -c "out quick on $device ")" = "$count" ]
disabled || exit 9
"$pf" -E >"$dir/lease" 2>&1
grep -Eq 'Token.*[0-9]+$' "$dir/lease" || exit 10
status
if [ -n "$warm" ]; then
    mkdir "$dir/warm"
    sleep 3
    "$pf" -a "$a" -vvsr | grep -E 'pass out|Packets:' || :
    printf '%s\n' "$rules" | "$pf" -a "$a" -f - 2>/dev/null
fi
mkdir "$dir/active"
if [ "${1:-}" = crash ]; then
    # Replace this dedicated child only. SIGKILL bypasses the controller's EXIT trap.
    sleep 2
    exec /bin/sh -c 'kill -KILL "$$"'
fi
if [ -n "$warm" ]; then sleep 4; else sleep 6; fi
"$pf" -a "$a" -vvsr | grep -E 'block drop|Packets:' || :
rollback
trap - EXIT
status
disabled && [ -z "$("$pf" -a "$a" -sr)" ] && [ "$before" = "$("$pf" -sr)" ] || exit 11
echo "PF disabled; anchor empty; main rules unchanged"
}

if [ "$crash" != no ]; then
    # The observer owns a separate fallback. Do not count fallback cleanup as success.
    observer_cleanup() {
        if [ -d "$dir" ] && [ "$(stat -f %u "$dir")" = 0 ]; then
            echo "Observer fallback cleanup" >&2
            rollback
        fi
    }
    trap observer_cleanup EXIT
    start=$(date +%s)
    ( control crash ) &
    child=$!
    rc=0
    wait "$child" || rc=$?
    echo "Dedicated PF controller exit=$rc"
    [ "$rc" = 137 ] || exit 14
    status
    [ "$("$pf" -a "$a" -sr | grep -c 'block drop out quick on lo0 ')" = 4 ] || exit 15
    mv "$dir/active" "$dir/dead"
    echo "After SIGKILL: 4 loopback rules still loaded"
    if [ "$crash" = restart ]; then
        snapshot=$("$pf" -a "$a" -sr)
        lease=$(cat "$dir/lease")
        grep -Eq 'Token.*[0-9]+$' "$dir/lease" || exit 21
        sleep 3
        ( control resume ) &
        replacement=$!
        echo "Supervisor restarted controller: $child -> $replacement"
        [ "$child" != "$replacement" ] || exit 22
        wait "$replacement"
        "$pf" -a "$a" -vvsr | grep -E 'block drop|Packets:' || :
    fi
    for tick in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
        [ -d "$dir" ] || break
        sleep 1
        if [ "$tick" = 5 ]; then
            "$pf" -a "$a" -vvsr | grep -E 'block drop|Packets:' || :
        fi
    done
    [ ! -d "$dir" ] || exit 16
    trap - EXIT
    status
    disabled && [ -z "$("$pf" -a "$a" -sr)" ] && [ "$before" = "$("$pf" -sr)" ] || exit 17
    echo "Watchdog verified after $(($(date +%s) - start))s: PF disabled; anchor empty; main rules unchanged"
else
    control normal
fi
'''
AUTH = '''on run argv
set cmd to "/bin/sh -c " & quoted form of (item 1 of argv) & " probe"
repeat with i from 2 to count of argv
    set cmd to cmd & " " & quoted form of (item i of argv)
end repeat
return do shell script cmd with administrator privileges
end run'''

def https():
    return subprocess.check_output(['/usr/bin/curl', '-q', '-fsS', '--max-time', '4',
        '-o', '/dev/null', '-w', '%{http_code}', 'https://www.apple.com/library/test/success.html'], text=True)

def probe(pair):
    tcp, udp = pair
    with socket.socket(tcp.family, socket.SOCK_STREAM) as client:
        client.settimeout(.35)
        # A local connect_ex can report success before the peer accepts.
        ok = False
        if client.connect_ex(tcp.getsockname()) == 0:
            try:
                client.sendall(b'T')
                with tcp.accept()[0] as peer:
                    peer.settimeout(.35)
                    ok = peer.recv(1) == b'T'
            except (TimeoutError, PermissionError, ConnectionError):
                pass
    with socket.socket(udp.family, socket.SOCK_DGRAM) as client:
        client.settimeout(.35)
        try:
            client.sendto(b'P', udp.getsockname())
            delivered = udp.recvfrom(8)[0] == b'P'
        except (TimeoutError, PermissionError):
            delivered = False
    return ok, delivered

MEMORY_FAULTS = ('memory', 'dual')
FAULTS = {
    'activation': ('dead', 'resumed'),
    'twice': ('active', 'dead', 'again', 'resumed'),
    'unavailable': ('active', 'dead'),
}

def monitor_restart(active, listeners, fault=None):
    phases = FAULTS.get(fault, ('active', 'dead', 'resumed'))
    if fault in MEMORY_FAULTS:
        phases = ('active', 'dead')
    counts = dict.fromkeys(phases, 0)
    with concurrent.futures.ThreadPoolExecutor(5) as pool:
        web = {}
        while not active.with_name('done').exists():
            phase = next((p for p in phases if active.with_name(p).exists()), None)
            if not phase:
                if not active.parent.exists():
                    sys.exit('Controller markers lost')
                time.sleep(.02)
                continue
            if phase not in web:
                web[phase] = pool.submit(https)
            values = list(pool.map(probe, listeners))
            if values != [(False, False)] * 2:
                sys.exit(f'Delivery during {phase}: {values}')
            if active.with_name(phase).exists():
                counts[phase] += 1
        codes = {p: f.result() for p, f in web.items()}
        print('Blocked rounds by phase:', counts, 'HTTPS:', codes, flush=True)
        if not all(counts.values()) or set(codes.values()) != {'200'}:
            sys.exit('Incomplete restart checks')
        return values, '200'

def launchd_script(controller=False, fault=None):
    script = pathlib.Path(__file__).with_name('launchd.sh').read_text()
    script = ('managed=yes\n' if controller else 'managed=no\n') + script
    if fault:
        if fault not in FAULTS and fault != 'volatile' and fault not in MEMORY_FAULTS:
            raise ValueError(fault)
        script = 'fault=' + fault + '\n' + script
    root = ROOT.replace('# LAUNCHD_PROBE', '[ "$#" = 2 ] || exit 2\n' + script)
    subprocess.run(['/bin/sh', '-n', '-c', root], check=True)
    return root

def run(stack, crash=False, restart=False, launchd=False, controller=False, faults=False, volatile=False, memory=False):
    controller = controller or volatile or memory
    launchd = launchd or controller
    listeners = []
    port = 0
    for family, ip in [(socket.AF_INET, '127.0.0.1'), (socket.AF_INET6, '::1')]:
        pair = []
        for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
            s = stack.enter_context(socket.socket(family, kind))
            s.settimeout(.35)
            s.bind((ip, port))
            port = s.getsockname()[1]
            if kind == socket.SOCK_STREAM:
                s.listen(5)
            pair.append(s)
        listeners.append(pair)
    def sample(label):
        with concurrent.futures.ThreadPoolExecutor(3) as pool:
            web = pool.submit(https)
            values = list(pool.map(probe, listeners))
            print(label, 'IPv4/IPv6 (TCP,UDP) delivered:', values, 'HTTPS:', web.result(), flush=True)
            return values, web.result()
    good = ([(True, True)] * 2, '200')
    for fault in MEMORY_FAULTS if memory else FAULTS if faults else ['volatile' if volatile else None]:
        if fault:
            print('Scenario:', fault, flush=True)
        if sample('before') != good or port < 49152:
            sys.exit('Baseline failed, no changes')
        name = uuid.uuid4().hex[:16]
        print('port', port, 'anchor com.apple/lxp' + name, flush=True)
        args = ['restart'] if restart else ['crash'] if crash else []
        job = subprocess.Popen(['/usr/bin/osascript', '-e', AUTH, launchd_script(controller, fault) if launchd else ROOT, name, str(port), *args])
        active = pathlib.Path('/private/tmp/lxp' + name + '/active')
        dead = active.with_name('dead')
        during = None
        try:
            while job.poll() is None:
                marker = dead if crash or fault == 'activation' else active
                if marker.exists() and (not launchd or active.with_name("live").exists()):
                    if restart or launchd:
                        during = monitor_restart(active, listeners, fault)
                        break
                    during = sample('after SIGKILL' if crash else 'during')
                    if not marker.exists():
                        sys.exit('Measurement exceeded active window')
                    break
                time.sleep(.05)
        finally:
            code = job.wait()
            after = sample('after')
        if code or after != good or during != ([(False, False)] * 2, '200'):
            sys.exit('Not all conditions verified')
        print('PASS: new loopback flows blocked only during test')

if __name__ == '__main__':
    subprocess.run(['/bin/sh', '-n', '-c', ROOT], check=True)
    if sys.argv[1:] not in (['--live'], ['--live', '--crash'], ['--live', '--restart'], ['--live', '--launchd'], ['--live', '--controller'], ['--live', '--faults'], ['--live', '--volatile'], ['--live', '--memory']):
        sys.exit('Pass --live for the authorized test')
    with contextlib.ExitStack() as stack:
        run(stack, crash='--crash' in sys.argv, restart='--restart' in sys.argv, launchd='--launchd' in sys.argv,
            controller='--controller' in sys.argv or '--faults' in sys.argv, faults='--faults' in sys.argv,
            volatile='--volatile' in sys.argv, memory='--memory' in sys.argv)
