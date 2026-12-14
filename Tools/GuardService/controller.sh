#!/bin/sh
# Runs only from a root-owned, digest-checked session. No global PF flush or disable.
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
umask 077
D=/private/var/run/lxpilot-guard
[ "$(id -u)" = 0 ] && [ "$(stat -f %u "$D")" = 0 ] || exit 2
cd "$D"
id=$(cat nonce)
mode=$(cat mode)
anchor="dev.lxpilot/g$id"
if [ "$mode" = probe ]; then
    anchor="com.apple/lxp$id"
else
    . "$D/filter.sh"
    pf_names
fi
prefix="local.lxpilot.g$id"
core="system/$prefix.core"
dns="system/$prefix.dns"
guard="system/$prefix.guard"
bin=/Library/PrivilegedHelperTools/sing-box-lxd
dev() { route -n get "$1" 2>/dev/null | awk '/interface:/ {print $2; exit}'; }
state() { printf '%s\n' "$1" >next; chmod 644 next; mv next state; }
valid() { [ "$(cat "$D/nonce" 2>/dev/null)" = "$id" ]; }
loaded() { launchctl print "$1" >/dev/null 2>&1; }
alive() { launchctl print "$1" 2>/dev/null | grep -Eq '^[[:space:]]*pid = [0-9]'; }
unload() {
    if loaded "$1"; then launchctl bootout "$1" >/dev/null 2>&1 || :; fi
    for _ in $(seq 1 25); do
        if ! loaded "$1"; then return 0; fi
        sleep .1
    done
    return 1
}
own_rules() {
    existing=$(pfctl -a "$anchor" -sr 2>/dev/null) || return 1
    [ -z "$existing" ] || { [ -s installed ] && [ "$existing" = "$(cat installed)" ]; }
}
load_rules() {
    own_rules || return 1
    pfctl -a "$anchor" -R -o none -f "$1" 2>/dev/null || return 1
    pfctl -a "$anchor" -sr >next-installed 2>/dev/null || return 1
    [ "$(grep -c '^block drop out quick' next-installed)" = "$(wc -l <"$1" | tr -d ' ')" ] &&
        ! grep -qv '^block drop out quick' next-installed && mv next-installed installed
}
# Only used to invalidate the current road tunnel. Even identical samples never authorize bypass.
road_path() {
    route -n get default 2>/dev/null | awk '
        $1=="gateway:" {gateway=$2}
        $1=="interface:" {device=$2}
        END {if (!gateway || !device) exit 1; print device, gateway}'
}
prepare_path() {
    [ "$mode" = session ] || return 0
    # Called with the previous core unloaded, the DNS gate closed and PF blocking all targets.
    next_path=$(road_path) || return 1
    next_control=$(dev 1.1.1.1)
    [ -n "$next_control" ] && [ "$(road_path)" = "$next_path" ] || return 1
    printf '%s\n' "$next_path" >road || return 1
    printf '%s\n' "$next_control" >control || return 1
}
same_path() {
    [ "$mode" != session ] || { [ -s road ] && [ "$(road_path)" = "$(cat road)" ]; }
}
check_path() {
    if [ "$mode" = session ]; then
        same_path && [ "$(dev 1.1.1.1)" = "$(cat control)" ]
        return
    fi
    [ "$(dev default)" = "$(cat default)" ] || return 1
    [ "$(dev 1.1.1.1)" = "$(cat control)" ] || return 1
}
check_targets() {
    while read -r ip; do
        [ "$(dev "$ip")" = "$1" ] || return 1
    done <targets
}
find_tun() {
    ifconfig -a | awk '/^utun[0-9]+:/ { split($1,b,":"); u=b[1]; next }
        /^[^[:space:]]/ {u=""} $1=="inet" && $2=="172.31.253.1" && u!="" {print u}'
}
detach_routes() {
    [ "$mode" = probe ] && [ -f device ] || return 0
    old=$(cat device)
    while read -r ip; do
        if [ -f "added.$ip" ] && [ "$(dev "$ip")" = "$old" ]; then
            route -n delete -host "$ip" -interface "$old" >/dev/null 2>&1 || :
        fi
        rm -f "added.$ip"
    done <targets
}
pf_release() {
    [ -f lease ] || return 0
    token=$(awk '/Token/ {print $NF; exit}' lease)
    case "$token" in ''|*[!0-9]*) return 1;; esac
    pfctl -X "$token" >/dev/null 2>&1 || return 1
    rm -f lease
}
cleanup() {
    valid || return 0
    state stopping
    rm -f ready
    if [ -f lease ] || [ -f shared ]; then load_rules closed || :; fi
    detach_routes
    unload "$core" || return 1
    while read -r suffix; do
        file=/private/etc/resolver/$suffix
        if [ "$mode" = session ]; then
            if [ "$(readlink "$file" 2>/dev/null)" = "$D/resolver-$id" ]; then unlink "$file" || return 1; fi
        elif [ "$file" -ef resolver ]; then
            unlink "$file" || return 1
        fi
    done <domains
    unload "$dns" || return 1
    rm -f home.json
    if [ -f owned ]; then
        own_rules || return 1
        pfctl -a "$anchor" -F rules >/dev/null 2>&1 || return 1
        existing=$(pfctl -a "$anchor" -sr 2>/dev/null) && [ -z "$existing" ] || return 1
    fi
    if [ "$mode" = session ]; then pf_detach || return 1; fi
    pf_release || return 1
    state stopped
}
activate() {
    [ -z "$(find_tun)" ] || return 1
    unload "$core" || return 1
    prepare_path || return 1
    launchctl bootstrap system "$D/core.plist" || return 1
    for tick in $(seq 1 45); do
        nic=$(find_tun)
        if [ -n "$nic" ] && alive "$core"; then break; fi
        sleep .1
    done
    echo "$nic" | grep -Eq '^utun[0-9]+$' || return 1
    ! grep -Fxq "$nic" initial || return 1
    printf '%s\n' "$nic" >device
    chmod 644 device
    if [ "$mode" = probe ]; then
        while read -r ip; do
            route -n add -host "$ip" -interface "$nic" || return 1
            : >"added.$ip"
        done <targets
    fi
    check_path && check_targets "$nic" && alive "$core" || return 1
    if [ -s domains ]; then
        alive "$dns" || return 1
        sample=$(head -1 domains)
        dig +time=1 +tries=1 +short -p "$(cat upstream)" @127.0.0.1 "$sample" A | grep -Eq '^198\.19\.' || return 1
    fi
    sed "s/on ! utun4294967295 /on ! $nic /g" open >verified
    load_rules verified || return 1
    check_path && check_targets "$nic" && alive "$core" || return 1
    healthy || return 1
    publish road || return 1
    state active
}
healthy() {
    [ "$mode" = session ] || return 0
    pfctl -s info 2>/dev/null | grep -q '^Status: Enabled' || return 1
    pf_linked || return 1
    pfctl -a "$anchor" -sr 2>/dev/null | cmp -s installed - || return 1
    while read -r suffix; do
        [ "$(readlink "/private/etc/resolver/$suffix" 2>/dev/null)" = "$D/resolver-$id" ] || return 1
    done <domains
}
publish() {
    if [ ! -f auto-home ]; then : >ready; return; fi
    generation=$(uuidgen | tr -d '-' | tr 'A-F' 'a-f' | cut -c1-16)
    printf '%s\n' "$generation" | grep -Eq '^[0-9a-f]{16}$' || return 1
    printf '%s %s\n' "$1" "$generation" >next-ready && chmod 644 next-ready && mv next-ready ready
}

# Verify the actual next hop for the home pool as well as the default route.
# Stale home answers are never sent through a road TUN.
route_pair() {
    route -n get "$@" 2>/dev/null | awk '
        $1=="gateway:" {gateway=$2}
        $1=="interface:" {device=$2}
        END {if (!gateway || !device) exit 1; print device, gateway}'
}
home_path() {
    pair=$(road_path) || return 1
    lan=${pair%% *}
    printf '%s\n' "$lan" | grep -Eq '^en[0-9]+$' || return 1
    [ "${pair#* }" = "$gateway" ] && [ "$(route_pair 198.18.0.1)" = "$pair" ] || return 1
    [ "$(dev "$gateway")" = "$lan" ] || return 1
    source4=$(ipconfig getifaddr "$lan" 2>/dev/null) || return 1
    [ -n "$source4" ] || return 1
    # Scoped routes on unrelated utuns can appear or disappear at any time.
    # Include the IPv6 next hop in the identity only when we actually use it.
    family=home4
    next6=-
    if ifconfig "$lan" 2>/dev/null | awk '$1=="inet6" && $2~/^[23][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]:/ &&
            !/tentative|duplicated|detached/ {found=1} END {exit !found}' &&
       candidate6=$(route_pair -inet6 default) && [ "${candidate6%% *}" = "$lan" ] &&
       [ "$(route_pair -inet6 2001:2::1)" = "$candidate6" ]; then
        family=home
        next6=$candidate6
    fi
    printf '%s %s %s %s\n' "$family" "$pair" "$source4" "$next6"
}
observe_home() {
    candidate=$(home_path) || return 1
    revision=$("$D/LxGuardHome" "$D" 2>/dev/null) || return 1
    printf '%s\n' "$revision" | grep -Eq '^[0-9a-f]{16}$' || return 1
    [ "$(home_path)" = "$candidate" ] || return 1
    printf '%s %s\n' "$revision" "$candidate"
}
home_dns() {
    "$D/LxGuardDNS" --verify-home "$D/home.json" "$D/policy.json" "$1" "$2" >/dev/null 2>&1
}
at_home() {
    [ -f ready ] && alive "$dns" && ! loaded "$core" && [ -z "$(find_tun)" ] &&
        [ "$(home_path)" = "$homeRoute" ] && healthy
}
enter_home() {
    # Called only after two matching, independent observations and a DNS probe.
    homeRoute=${1#* }
    homeRevision=${1%% *}
    template=${homeRoute%% *}
    device=$(printf '%s\n' "$homeRoute" | awk '{print $2}')
    case "$template" in home|home4) :;; *) return 1;; esac
    printf '%s\n' "$device" | grep -Eq '^en[0-9]+$' || return 1
    rm -f ready || return 1
    load_rules closed || return 1
    state switching || return 1
    unload "$core" || return 1
    for tick in $(seq 1 20); do [ -n "$(find_tun)" ] || break; sleep .1; done
    [ -z "$(find_tun)" ] && ! loaded "$core" || return 1
    rm -f device
    [ "$(observe_home)" = "$1" ] && healthy && alive "$dns" || return 1
    sed "s/on ! en4294967295 /on ! $device /g" "$template" >verified || return 1
    load_rules verified && healthy && [ "$(home_path)" = "$homeRoute" ] || return 1
    publish "$template $homeRevision" || return 1
    dig +time=2 +tries=1 +short -p "$(cat front)" @127.0.0.1 "$(head -1 domains)" A |
        grep -Eq '^198\.18\.' || return 1
    at_home && state home
}
road_ready() {
    healthy && same_path && alive "$core" && [ "$(find_tun)" = "$nic" ] &&
        check_targets "$nic" && { [ ! -s domains ] || alive "$dns"; }
}
recover_road() {
    while [ ! -e stop ]; do
        rm -f ready
        load_rules closed || return 1
        if healthy; then state blocked; else state degraded; fi
        unload "$core" || return 1
        if healthy && activate; then return 0; fi
        rm -f ready
        load_rules closed || return 1
        if healthy; then state blocked; else state degraded; fi
        sleep 3
    done
}
handoff() {
    gateway=$(plutil -extract gateway raw home.json)
    current=road
    last=""
    next=0
    while [ ! -e stop ]; do
        sleep .4
        now=$(date +%s)
        if [ "$current" = home ]; then
            if at_home; then
                if [ "$now" -lt "$next" ] && [ "$((next - now))" -le 3 ]; then continue; fi
                if [ "$(observe_home)" = "$last" ] && at_home; then
                    touch -c ready state
                    next=$((now + 3))
                    continue
                fi
            fi
        elif road_ready; then
            touch state
            [ -f committed ] || continue
            if [ "$now" -lt "$next" ] && [ "$((next - now))" -le 10 ]; then continue; fi
            next=$((now + 3))
            seen=$(observe_home) || { last=""; continue; }
            if [ "$seen" != "$last" ]; then last=$seen; continue; fi
            revision=${seen%% *}
            seenPath=${seen#* }
            if ! home_dns "$revision" A ||
               { [ "${seenPath%% *}" = home ] && ! home_dns "$revision" AAAA; }; then
                last=""
                continue
            fi
            if road_ready && enter_home "$seen"; then
                current=home
                next=0
                continue
            fi
        fi
        current=road
        last=""
        next=$((now + 10))
        recover_road
    done
}
supervise() {
    state starting
    if [ -f committed ] && [ -f auto-home ]; then
        # A launchd restart owns the same directory, lease and resolver links.
        # Revoke the last publication before inspecting any user or network state.
        rm -f ready
        { [ -s lease ] || [ -f shared ]; } && [ -f owned ] || exit 33
        recover_road
        handoff
        return
    fi
    [ ! -e owned ] || exit 33
    if [ "$mode" = session ]; then pf_empty "$anchor" || { state conflict; exit 34; }; fi
    : >owned
    load_rules closed
    if [ "$mode" = session ]; then
        if ! pf_connect || ! pf_activation || ! pf_states_clear; then
            state conflict
            exit 34
        fi
    else
        pfctl -E >lease 2>&1
        grep -Eq 'Token.*[0-9]+$' lease
    fi
    if [ -s domains ]; then
        launchctl bootstrap system "$D/dns.plist"
        for tick in $(seq 1 30); do
            if dig +time=1 +tries=1 -p "$(cat front)" @127.0.0.1 health.invalid A 2>/dev/null | grep -q 'status: NOERROR'; then break; fi
            sleep .1
        done
        alive "$dns"
        dig +time=1 +tries=1 -p "$(cat front)" @127.0.0.1 health.invalid A | grep -q "status: NOERROR"
        if [ "$mode" = session ]; then
            mv resolver "resolver-$id"
            while read -r suffix; do ln -sh "$D/resolver-$id" "/private/etc/resolver/$suffix"; done <domains
        else
            while read -r suffix; do ln -h resolver "/private/etc/resolver/$suffix"; done <domains
        fi
    fi
    activate || { state failed; exit 31; }
    if [ -f auto-home ]; then handoff; return; fi
    while [ ! -e stop ]; do
        sleep .4
        if ! road_ready; then
            rm -f ready
            load_rules closed
            detach_routes
            if healthy; then state blocked; else state degraded; fi
            if [ "$mode" = probe ]; then
                sleep 9
                pfctl -a "$anchor" -vvsr >counters
            else
                sleep 3
            fi
            while [ ! -e stop ]; do
                unload "$core" || exit 32
                if healthy && activate; then break; fi
                rm -f ready
                load_rules closed
                detach_routes
                if healthy; then state blocked; else state degraded; fi
                sleep 4
            done
        elif [ "$mode" = session ]; then
            touch state
        fi
    done
    cleanup
}
case "$1" in
    supervise) supervise;;
    cleanup) unload "$guard"; cleanup;;
    *) exit 2;;
esac
