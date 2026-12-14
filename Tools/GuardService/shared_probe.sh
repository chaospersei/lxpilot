# The runner prefixes the actual filter functions. Test only an already enabled
# filter, never activate, release a reference, alter the main rules or touch NAT.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
umask 077
id=$1
port=$2
case "$id" in ''|*[!0-9a-f]*) exit 2;; esac
[ "${#id}" = 16 ] || exit 2
case "$port" in ''|*[!0-9]*) exit 2;; esac
[ "${#port}" = 5 ] && [ "$port" -ge 49152 ] && [ "$port" -le 65535 ] || exit 3
[ "$(id -u)" = 0 ] && [ "$(pf_status)" = enabled ] || exit 4
[ ! -e /private/var/run/lxpilot-guard ] || exit 5
D=/private/var/run/lxp-shared-$id
mkdir -m 711 "$D"
cd "$D"

# A second root process is armed BEFORE installing either rule. Narrow cleanup
# also works if a readback check fails or the foreground is killed.
rollback() {
    [ -f live ] || return 0
    for name in "$anchor" "$link"; do
        pfctl -a "$name" -F rules >/dev/null 2>&1 || return 33
    done
    rm -f live
    touch done
}
finish() {
    rollback || return 1
    if [ ! -f live ]; then
        rm -f before after installed next-installed target call.owned call.expected call.pf filter.initial filter.layout \
              shared armed active done counters
        cd /
        rmdir "$D"
    fi
}
trap finish EXIT
trap 'exit 9' HUP TERM INT
snapshot() {
    [ "$(pf_status)" = enabled ] || return 1
    pfctl -sr 2>/dev/null || return 1
    pfctl -sn 2>/dev/null || return 1
    for op in -sr -sn; do
        pfctl -a 'com.apple.internet-sharing/*' "$op" 2>/dev/null || return 1
    done
    # Compare enable references without printing or persisting their tokens.
    # TIMESTAMP is the elapsed time since each reference was acquired.
    (set -o pipefail; pfctl -s References 2>/dev/null |
        awk '/^[[:space:]]*[0-9]+[[:space:]]/ {sub(/[[:space:]]+[0-9]+ days? .*/, ""); print}' |
        sort | shasum -a 256) || return 1
}
same() { snapshot >after && cmp -s before after; }
pf_plan || { echo "No compatible filter hook"; exit 10; }
[ "$(cat filter.initial)" = enabled ] || exit 11
pf_empty "$link" || exit 12
snapshot >before
echo "Initial PF enabled, layout $(cat filter.layout)"
for family in inet inet6; do
    address=127.0.0.1
    if [ "$family" = inet6 ]; then address=::1; fi
    for transport in tcp udp; do
        echo "block drop out quick on lo0 $family proto $transport from any to $address port = $port"
    done
done >target
pfctl -a "$anchor" -n -o none -f target >/dev/null 2>&1 || exit 13
(
    trap - EXIT INT TERM
    trap '' HUP
    touch armed
    sleep 12
    rollback
) </dev/null >/dev/null 2>&1 &
timer=$!
for n in $(seq 1 30); do [ ! -f armed ] || break; sleep .1; done
[ -f armed ] || { echo "Watchdog did not signal"; exit 14; }
kill -0 "$timer" || { echo "Watchdog exited"; exit 14; }
same || { echo "PF baseline changed"; exit 14; }
touch live
load_rules target || { echo "Isolated rules rejected"; exit 15; }
if ! pf_connect; then
    echo "Call site readback failed"
    pfctl -a "$link" -sr 2>/dev/null | grep -F "$id" || :
    exit 16
fi
[ "$(cat filter.initial)" = enabled ] && pf_activation && [ -f shared ] && same || exit 17
touch active
sleep 5
pf_linked && same || exit 18
pfctl -a "$anchor" -vvsr >counters 2>/dev/null
echo "Evaluations $(awk '/Evaluations:/{for(i=1;i<=NF;i++) if ($i=="Evaluations:") print $(i+1)}' counters | tr '\n' ' ')"
echo "Counters $(awk '/Packets:/{for(i=1;i<=NF;i++) if ($i=="Packets:") print $(i+1)}' counters | tr '\n' ' ')"
# The watchdog itself undoes the block, not just the normal EXIT handler.
wait "$timer"
[ -f done ] && [ ! -f live ] && pf_empty "$link" && pf_empty "$anchor" && same || exit 19
echo 'PASS: watchdog restored both anchors, PF enabled, main rules, NAT, sharing and references unchanged'
