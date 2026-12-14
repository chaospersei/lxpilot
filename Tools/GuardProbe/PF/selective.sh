# Injected after the shared read-only PF preflight. Port is owned by the probe.
case "$dnsport" in ''|*[!0-9]*) exit 2;; esac
[ "$dnsport" -ge 1024 ] && [ "$dnsport" -le 65535 ] || exit 2
[ "${#name}" = 16 ] || exit 2
resolver="/private/etc/resolver/$name.private.lxp.test"
[ -d /private/etc/resolver ] && [ ! -e "$resolver" ] && [ ! -L "$resolver" ] || exit 20
rules="block drop out quick inet proto { tcp udp } from any to 198.19.0.2 port $port
block drop out quick inet proto { tcp udp } from any to 192.0.2.91 port $port
block drop out quick inet6 proto { tcp udp } from any to fd7a:6c78:7069:1::2 port $port"
printf '%s\n' "$rules" | "$pf" -n -a "$a" -f -
mkdir -m 711 "$dir"
cleanup() {
    [ -d "$dir" ] && [ "$(stat -f %u "$dir")" = 0 ] || return 0
    if [ "$resolver" -ef "$dir/dns" ]; then unlink "$resolver" || :; fi
    "$pf" -a "$a" -F rules >/dev/null 2>&1 || :
    if [ -f "$dir/lease" ]; then
        token=$(awk '/Token/ {print $NF; exit}' "$dir/lease")
        case "$token" in ''|*[!0-9]*) return 21;; esac
        "$pf" -X "$token" >/dev/null 2>&1 || return 22
        unlink "$dir/lease"
    fi
    rm -f "$dir/dns"
    rmdir "$dir/active" 2>/dev/null || :
    rmdir "$dir" 2>/dev/null || :
}
trap cleanup EXIT
trap 'exit 1' HUP TERM INT
( trap - EXIT; trap '' HUP; sleep 26; cleanup ) </dev/null >/dev/null 2>&1 &
printf 'nameserver 127.0.0.1\nport %s\n' "$dnsport" >"$dir/dns"
chmod 644 "$dir/dns"
printf '%s\n' "$rules" | "$pf" -a "$a" -f -
[ "$("$pf" -a "$a" -sr | grep -c 'block drop out quick')" = 6 ]
disabled || exit 23
"$pf" -E >"$dir/lease" 2>&1
grep -Eq 'Token.*[0-9]+$' "$dir/lease"
status | grep -q '^Status: Enabled'
ln -h "$dir/dns" "$resolver"
mkdir "$dir/active"
sleep 17
"$pf" -a "$a" -vvsr | grep -E 'block drop|Packets:' || :
cleanup
[ ! -d "$dir" ] && [ ! -e "$resolver" ] && disabled && [ -z "$("$pf" -a "$a" -sr)" ] && [ "$before" = "$("$pf" -sr)" ] || exit 24
trap - EXIT
echo 'PF disabled; anchor empty; main unchanged; scoped resolver removed'
