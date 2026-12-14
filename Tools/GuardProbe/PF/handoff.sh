# Passed by value through the system authorization dialog. Lab only.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
umask 077
tag=$1
port=$2
v4=$3
v6=$4
gateway=$5
case "$gateway" in *[!0-9.]*|'') exit 2;; esac
[ "$gateway" != "$v4" ] || exit 2
echo "$tag" | grep -Eq '^[0-9a-f]{16}$' && [ "${#tag}" = 16 ] || exit 2
case "$port" in ''|*[!0-9]*) exit 2;; esac
[ "$port" -ge 49152 ] && [ "$port" -le 65535 ] || exit 2
case "$v4" in *[!0-9.]*|'') exit 2;; esac
case "$v6" in *[!0-9a-f:]*|'') exit 2;; esac
case "$v6" in fd*:*|fc*:*) :;; *) exit 2;; esac
route -n get default | awk '/gateway:/ {print $2}' | grep -Fxq "$gateway" || exit 3
route -n get "$v4" | grep -Eq 'interface: en0$' || exit 3
route -n get -inet6 "$v6" | grep -Eq 'interface: en0$' || exit 3
a="com.apple/lxp$tag"
d="/private/var/run/lxph-$tag"
disabled() { pfctl -s info 2>/dev/null | grep -q '^Status: Disabled'; }
disabled || exit 4
before=$(pfctl -sr)
printf '%s\n' "$before" | grep -Eq '^anchor "com.apple/\*" (all|out all)$' || exit 4
for action in -sr -sn; do
    content=$(pfctl -a '*' "$action")
    if printf '%s\n' "$content" | grep -Ev '^[[:space:]]*((scrub-|nat-|rdr-|dummynet-)?anchor "|[{}]|$)' | grep -q .; then exit 5; fi
done
[ -z "$(pfctl -a "$a" -sr)" ] || exit 5
rules="block drop out quick inet proto { tcp udp } from any to $v4/32 port $port
block drop out quick inet6 proto { tcp udp } from any to $v6/128 port $port"
printf '%s\n' "$rules" | pfctl -n -a "$a" -f - 2>/dev/null
mkdir -m 711 "$d"
filter="dst port $port and (dst host $v4 or dst host $v6) and (tcp or udp)"
ours() {
    [ "$(ps -ww -p "$pid" -o command= 2>/dev/null)" = "/usr/sbin/tcpdump -p -i en0 -nn -l -t -q $filter" ]
}
stop_capture() {
    [ -s "$d/pid" ] || return 0
    pid=$(cat "$d/pid")
    if ours; then
        kill -TERM "$pid" 2>/dev/null || :
        for tick in 1 2 3 4 5 6 7 8 9 10; do
            if ! ours; then break; fi
            sleep .1
        done
        if ours; then kill -KILL "$pid" 2>/dev/null || :; sleep .1; fi
    fi
    if ours; then return 1; fi
    rm -f "$d/pid"
}
rollback() {
    [ -d "$d" ] || return 0
    if [ -f "$d/owned" ]; then pfctl -a "$a" -F rules >/dev/null 2>&1 || return 1; fi
    if [ -f "$d/lease" ]; then
        token=$(awk '/Token/ {print $NF; exit}' "$d/lease")
        case "$token" in ''|*[!0-9]*) return 1;; esac
        pfctl -X "$token" >/dev/null 2>&1 || return 1
        rm -f "$d/lease"
    fi
    stop_capture || return 1
    rm -f "$d/seen" "$d/owned" "$d/pid" "$d/capture" "$d/prepare" "$d/active"
    rmdir "$d"
}
trap rollback EXIT
trap 'exit 1' HUP TERM INT
( trap - EXIT; trap '' HUP; sleep 220; rollback ) </dev/null >/dev/null 2>&1 &
/usr/sbin/tcpdump -p -i en0 -nn -l -t -q "$filter" >"$d/seen" 2>"$d/capture" &
pid=$!
echo "$pid" >"$d/pid"
sleep 1
ours || { kill -TERM "$pid" 2>/dev/null || :; exit 11; }
touch "$d/prepare"
sleep 9
baseline=$(wc -l <"$d/seen" | tr -d ' ')
[ "$baseline" -ge 4 ] || exit 12
disabled && [ "$before" = "$(pfctl -sr)" ] || exit 6
touch "$d/owned"
printf '%s\n' "$rules" | pfctl -a "$a" -f - 2>/dev/null
[ "$(pfctl -a "$a" -sr | grep -c '^block drop out quick')" = 4 ] || exit 7
pfctl -E >"$d/lease" 2>&1
grep -Eq 'Token.*[0-9]+$' "$d/lease"
pfctl -s info | grep -q '^Status: Enabled'
touch "$d/active"
for tick in $(seq 1 18); do
    sleep 10
    pfctl -a "$a" -vvsr | awk -v t="$tick" '/Packets:/ {sum+=$5} END {print "t=" t*10, "blocked=" sum}'
done
pfctl -a "$a" -vvsr | grep 'Packets:'
# Ask for loss counters while the reader is still running. Avoid relying on SIGTERM
# to flush a quiet capture after the interface has been reassociated.
if ours; then
    kill -INFO "$pid" 2>/dev/null || echo 'Capture interrupted'
    sleep 2
else
    echo 'Capture interrupted'
fi
stop_capture
echo "baseline=$baseline final=$(wc -l <"$d/seen" | tr -d ' ')"
grep -E 'packets? (captured|dropped by kernel)|dropped by kernel' "$d/capture" || echo 'Capture incomplete'
rollback
trap - EXIT
disabled && [ -z "$(pfctl -a "$a" -sr)" ] && [ "$before" = "$(pfctl -sr)" ] || exit 10
echo 'PF disabled; anchor empty; main rules unchanged'
