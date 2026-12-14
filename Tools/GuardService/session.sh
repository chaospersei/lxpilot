#!/bin/sh
# Submitted by value to the system authorization dialog. Do not execute user-owned scripts as root.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
umask 077
D=/private/var/run/lxpilot-guard
bin=/Library/PrivilegedHelperTools/sing-box-lxd
mode=$1
id=$2
case "$id" in ''|*[!0-9a-f]*) exit 2;; esac
[ "${#id}" = 16 ] && [ "$(id -u)" = 0 ] || exit 2
prefix="local.lxpilot.g$id"
anchor="dev.lxpilot/g$id"
dev() { route -n get "$1" 2>/dev/null | awk '/interface:/ {print $2; exit}'; }
valid() { [ -d "$D" ] && [ ! -L "$D" ] && [ "$(stat -f %u "$D")" = 0 ] && [ "$(cat "$D/nonce")" = "$id" ]; }
# Enabling an idle PF must not activate another service's dormant rules.
inactive() {
    pfctl -s info 2>/dev/null | grep -q '^Status: Disabled' || return 1
    states=$(pfctl -ss 2>/dev/null) && [ -z "$states" ] || return 1
    for op in -sr -sn; do
        content=$(pfctl -a '*' "$op" 2>/dev/null) || return 1
        if printf '%s\n' "$content" | grep -Ev '^[[:space:]]*((scrub-|nat-|rdr-|dummynet-)?anchor "|[{}]|$)' | grep -q .; then
            return 1
        fi
    done
}
finish() {
    valid || return 0
    cd "$D"
    /bin/sh "$D/controller" cleanup || return 1
    [ "$(cat state)" = stopped ] || return 1
    if [ "$mode" = probe ]; then
        [ "$(dev 198.19.0.2)" = "$(cat fakepath)" ] && [ "$(dev 192.0.2.91)" = "$(cat ippath)" ] || return 1
        [ "$(dev default)" = "$(cat default)" ] && [ "$(dev 1.1.1.1)" = "$(cat control)" ] || return 1
        echo 'Routes restored; PF disabled; main unchanged; anchor empty'
    fi
    cd /
    valid && mv "$D" "$D.$id.finished" && rm -rf "$D.$id.finished"
}
if [ "$mode" = stop ]; then
    valid && [ "$(cat "$D/mode")" = session ] || exit 3
    finish
    exit 0
fi
case "$mode" in probe) anchor="com.apple/lxp$id";; session) :;; *) exit 2;; esac
front=$3
upstream=$4
shift 4
for port in "$front" "$upstream"; do
    case "$port" in ''|*[!0-9]*) exit 4;; esac
    [ "$port" -ge 1024 ] && [ "$port" -le 65535 ] || exit 4
done
[ "$front" != "$upstream" ] || exit 4
extra=""
if [ "$mode" = session ]; then
    extra="filter.sh LxGuardHome"
    case "$#" in 10) :;; 13) extra="$extra home.json home4 home";; *) exit 4;; esac
elif [ "$#" != 8 ]; then exit 4; fi
[ "$(stat -f %u "$bin")" = 0 ] && [ ! -L "$bin" ] && [ -x "$bin" ] || exit 5
[ -d /private/etc/resolver ] && [ ! -L /private/etc/resolver ] || exit 6
if [ "$mode" = probe ]; then
    inactive || { echo 'LXP_PF_CONFLICT' >&2; exit 7; }
    pfctl -sr | grep -Eq '^anchor "com.apple/\*" (all|out all)$' || exit 8
else
    if lsof -nP -iTCP:"$front" -iUDP:"$front" -iTCP:"$upstream" -iUDP:"$upstream" >/dev/null; then
        echo 'DNS port busy'; exit 8
    fi
fi
if [ "$mode" = probe ]; then
    contents=$(pfctl -a "$anchor" -sr) && [ -z "$contents" ] || exit 10
fi
! ifconfig -a | grep -Eq 'inet 172\.31\.253\.' || exit 11
[ ! -e "$D.$id.finished" ] && [ ! -L "$D.$id.finished" ] || exit 12
mkdir -m 711 "$D"
cd "$D"
printf '%s\n' "$id" >nonce
chmod 644 nonce
trap 'if valid; then cd /; rm -rf "$D"; fi' EXIT
for file in controller LxGuardDNS config.json policy.json domains targets closed open $extra; do
    src="/private/tmp/lxp-plan-$id/$file"
    [ ! -L "$src" ] && [ -f "$src" ] || exit 13
    cat "$src" >"$file"
    [ "$(shasum -a 256 "$file" | awk '{print $1}')" = "$1" ] || exit 14
    shift
done
if [ "$mode" = session ]; then
    chmod 755 LxGuardHome
    . "$D/filter.sh"
    pf_plan || { echo 'LXP_PF_CONFLICT' >&2; exit 7; }
    if [ "$(cat filter.initial)" = disabled ]; then
        inactive || { echo 'LXP_PF_CONFLICT' >&2; exit 7; }
    fi
fi
if [ -f home.json ]; then
    [ -s domains ] && [ -s home.json ] || exit 14
    chgrp nobody home.json
    chmod 640 home.json
    printf '1\n' >auto-home
    chmod 644 auto-home
fi
chmod 755 LxGuardDNS
chmod 644 policy.json
while read -r suffix; do
    case "$suffix" in ''|.*|*[!a-z0-9.-]*) exit 15;; esac
    if [ "$mode" = session ]; then
        scutil --dns | awk -v suffix="$suffix" '
            $1 == "domain" && $2 == ":" {
                name = tolower($3)
                if (name == suffix || (length(name) > length(suffix) &&
                    substr(name, length(name)-length(suffix)) == "." suffix)) conflict=1
            }
            END { exit conflict ? 1 : 0 }' || { echo "DNS conflict"; exit 16; }
    fi
    file="/private/etc/resolver/$suffix"
    [ ! -e "$file" ] && [ ! -L "$file" ] || exit 16
done <domains
[ -s targets ] && [ -s closed ] && [ -s open ] || exit 17
printf '%s\n' "$mode" >mode
printf '%s\n' "$front" >front
printf '%s\n' "$upstream" >upstream
printf 'nameserver 127.0.0.1\nport %s\n' "$front" >resolver
chmod 644 resolver
ifconfig -l | tr ' ' '\n' >initial
dev default >default
dev 1.1.1.1 >control
[ -s default ] && [ -s control ] || exit 18
dev 198.19.0.2 >fakepath
dev 192.0.2.91 >ippath
if [ "$mode" = probe ]; then
    [ "$(cat targets)" = "$(printf '198.19.0.2\n192.0.2.91')" ] || exit 19
    [ "$(cat domains)" = "$id.private.lxp.test" ] || exit 20
    for ip in 198.19.0.2 192.0.2.91; do
        if route -n get "$ip" | grep -Fq "destination: $ip"; then exit 21; fi
    done
fi
"$bin" check -c "$D/config.json"
pfctl -n -a "$anchor" -f closed
if [ -f auto-home ]; then
    for template in home4 home; do
        sed 's/on ! en4294967295 /on ! en0 /g' "$template" | pfctl -n -a "$anchor" -f -
    done
fi
job() {
    key=$1; user=$2; keep=$3; shift 3
    {
        echo '<plist version="1.0"><dict>'
        echo "<key>Label</key><string>$prefix.$key</string>"
        echo "<key>UserName</key><string>$user</string>"
        echo "<key>WorkingDirectory</key><string>$D</string>"
        echo "<key>RunAtLoad</key><true/><key>KeepAlive</key><$keep/>"
        echo "<key>StandardErrorPath</key><string>$D/$key.log</string>"
        echo '<key>ProgramArguments</key><array>'
        for arg in "$@"; do echo "<string>$arg</string>"; done
        echo '</array></dict></plist>'
    } >"$key.plist"
    plutil -lint "$key.plist"
}
touch dns.log; chown nobody dns.log
set -- "$D/LxGuardDNS" "$front" "$upstream" "$D/policy.json" "$D/ready"
if [ -f auto-home ]; then set -- "$@" "$D/home.json"; fi
job dns nobody true "$@"
job core root false "$bin" run -c "$D/config.json"
keepGuard=false
if [ -f auto-home ]; then keepGuard=true; fi
job guard root "$keepGuard" /bin/sh "$D/controller" supervise
trap 'rc=$?; if valid; then if [ "$mode" = probe ]; then tail -n 6 guard.log core.log dns.log >&2 2>/dev/null || :; fi; finish || echo "Cleanup verification failed"; fi; exit "$rc"' EXIT
trap 'exit 1' HUP TERM INT
( trap - EXIT; trap '' HUP; sleep 55; if valid && [ ! -e "$D/committed" ]; then finish; fi ) </dev/null >/dev/null 2>&1 &
launchctl bootstrap system "$D/guard.plist"
await_state() {
    for tick in $(seq 1 120); do
        s=$(cat state 2>/dev/null || :)
        if [ "$s" = conflict ]; then echo 'LXP_PF_CONFLICT' >&2; return 1; fi
        [ "$s" != failed ] || return 1
        if [ "$s" = "$1" ]; then return 0; fi
        sleep .1
    done
    echo "Expected $1, got $s"; return 1
}
await_state active
echo "Active $(cat device)"
if [ "$mode" = session ]; then
    : >committed
    trap - EXIT
    exit 0
fi
sleep 8
launchctl kill SIGKILL "system/$prefix.core"
await_state blocked
echo 'Test core killed; protected targets blocked'
await_state active
echo "Recovered $(cat device)"
grep -E 'block drop|Packets:' counters
sleep 7
finish
trap - EXIT
