#!/bin/sh
# Offline: source controller functions only. No privileged operations or network access.
set -eu
source_dir=$(cd "$(dirname "$0")" && pwd)
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
cd "$D"
sed -n '/^inactive() {/,/^finish() {/p' "$source_dir/session.sh" | sed '$d' >hooks
sed -n '/^dev() {/,/^case "\$1" in$/p' "$source_dir/controller.sh" | sed '$d' >functions
. ./hooks
. ./functions
# Interpose every system tool that can change network or service state.
launchctl() { echo "unexpected launchctl" >&2; exit 93; }
route() { echo "unexpected route" >&2; exit 94; }
pfctl() {
    case "$*" in
        '-s info') echo "Status: $status for 0 days 00:31:50";;
        '-ss') [ "$connections" = no ] || echo active;;
        '-a * -sr'|'-a * -sn') [ "$foreign" = no ] || echo 'pass all';;
        '-sr') cat table;;
        '-a com.apple -s Anchors') cat children;;
        '-a dev.lxpilot -s Anchors') :;;
        "-a $prior -sr") cat previous;;
        "-a $prior -sn"|"-a $prior -s Anchors") :;;
        "-a $anchor -sr") cat policy;;
        "-a $link -sr") cat call;;
        "-a $anchor -sn"|"-a $link -sn"|"-a $anchor -s Anchors"|"-a $link -s Anchors") :;;
        "-n -a $link -R -f call.pf"|"-nv -a $link -R -f call.pf") /sbin/pfctl "$@" 2>lint;;
        "-a $link -R -f call.pf") sed 's/$/ all/' call.pf >call;;
        "-a $link -F rules") : >call;;
        '-E') [ "$status" = Disabled ] || exit 96; status=Enabled; echo 'Token : 123456';;
        '-X 123456') [ "$status" = Enabled ] || exit 97; status=Disabled;;
        *) echo "$*" >>unexpected; exit 95;;
    esac
}
. "$source_dir/filter.sh"
id=1010101010101010
anchor="dev.lxpilot/g$id"
pf_names
status=Disabled
foreign=no
connections=no
prior=com.apple/000.lxpilot.0000000000000000
touch call policy previous
printf '%s\n' 'scrub-anchor "com.apple/*" all fragment reassemble' 'anchor "com.apple/*" all' >table
printf '%s\n' '  200.AirDrop' '  250.ApplicationFirewall' >children
cp table baseline
status=Enabled
if inactive; then exit 1; fi
status=Disabled
foreign=yes
if inactive; then exit 2; fi
foreign=no
connections=yes
if inactive; then exit 3; fi
connections=no
status=Enabled
echo 'anchor "com.apple.internet-sharing" all' >>table
pf_plan
[ "$(cat filter.layout)" = linked ]
[ "$anchor" = "dev.lxpilot.g$id" ]
pf_connect
pf_activation
[ -f shared ] && [ ! -e lease ] || exit 4
pf_release
[ "$status" = Enabled ]
grep -qF "$anchor" call
cp call saved
cp baseline table
pf_linked
echo 'pass quick all' >>table
pf_linked
echo '  000.early' >>children
if pf_linked; then exit 5; fi
sed '/early/d' children >later && mv later children
echo "  $prior" >>children
pf_linked
echo 'pass quick all' >previous
if pf_linked; then exit 5; fi
: >previous
echo 'pass quick all' >call
if pf_linked || pf_detach; then exit 6; fi
grep -q pass call
cp saved call
pf_detach
[ ! -s call ]
rm call.owned call.pf call.expected shared
echo 'pass quick all' >policy
if pf_plan || own_rules; then exit 7; fi
: >policy
echo 'pass quick all' >table
if pf_plan; then exit 8; fi
echo 'anchor "dev.lxpilot/*" out all' >table
cat baseline >>table
status=Disabled
pf_plan
[ "$(cat filter.layout)" = direct ] && [ ! -f call.pf ] || exit 9
[ "$anchor" = "dev.lxpilot/g$id" ]
pf_connect
pf_activation
[ "$status" = Enabled ] && [ -s lease ] && [ ! -f shared ] || exit 10
pf_detach
pf_release
[ "$status" = Disabled ] && [ ! -f lease ] && [ ! -e unexpected ] || exit 11
echo 'PASS: shared PF, sharing changes, foreign edits, conflicts, direct hook and owned reference'
# Reuse the linked layout during handoff. A no-op health check hides interactions
# between PF's periodic inspection and the controller's long-lived state.
status=Enabled
cp baseline table
pf_plan
pf_connect
[ -f call.pf ] && pf_linked
mode=session
gateway=10.10.0.1
core=core
dns=dns
isHome=yes
v6=no
v6route='en0 fe80::1%en0'
global6=no
proof=aaaaaaaaaaaaaaaa
live=yes
routeOK=yes
clock=100
role=road
road_path() { [ "$isHome" = yes ] && echo "en0 $gateway" || echo 'en0 10.1.1.1'; }
route_pair() {
    case "$1" in
        -inet6) [ "$v6" = yes ] || return 1; echo "$v6route";;
        *) [ "$routeOK" = yes ] && road_path || echo 'utun1 10.11.0.1';;
    esac
}
dev() { echo en0; }
ipconfig() { echo 10.10.0.5; }
ifconfig() {
    echo '    inet6 fe80::1%en0 prefixlen 64'
    if [ "$global6" = yes ]; then echo '    inet6 2001:db8::1 prefixlen 64'; fi
}
plutil() { echo "$gateway"; }
find_tun() { if [ "$live" = yes ]; then echo utun42; fi; }
alive() { [ "$1" = "$dns" ] || [ "$live" = yes ]; }
loaded() { alive "$1"; }
unload() { [ "$1" = "$core" ] && [ ! -e ready ] && [ "$role" = closed ] || exit 99; live=no; }
healthy() { pf_linked; }
road_ready() { [ "$live" = yes ]; }
load_rules() {
    [ ! -e ready ] || exit 89
    if [ "$1" = closed ]; then role=closed; else
        grep -q 'on ! en0 ' "$1" || exit 90
        role=home
    fi
}
dig() { echo 198.18.0.7; }
date() { echo "$clock"; }
activate() {
    [ "$role" = closed ] && [ "$live" = no ] || exit 91
    live=yes
    role=road
    publish road
    state active
}
cat >LxGuardHome <<'HELPER'
#!/bin/sh
cat proof
HELPER
cat >LxGuardDNS <<'HELPER'
#!/bin/sh
[ "$1" = --verify-home ] || exit 10
echo "$5" >>calls
[ ! -e denied ]
HELPER
chmod 700 LxGuardHome LxGuardDNS
touch auto-home committed
echo "$proof" >proof
echo 'block drop out quick on ! en4294967295 inet from any to 198.18.0.0/16' >home4
cp home4 home
echo 'example.test' >domains
echo 55555 >front
iteration=0
sleep() {
    iteration=$((iteration+1))
    clock=$((clock+12))
    case "$iteration" in
        1) :;;
        2) [ "$live" = yes ]; echo bbbbbbbbbbbbbbbb >proof;;
        3) [ "$live" = yes ]; touch denied;;
        4) [ "$live" = yes ]; rm denied;;
        5) [ "$live" = yes ];;
        6) [ "$live" = no ] && grep -q '^home4 bbbbbbbbbbbbbbbb ' ready && ! grep -q AAAA calls || exit 6
           old=$(cat ready);;
        7|8|9) [ "$live" = no ] && [ "$(cat ready)" = "$old" ] || { echo 'Unexpected home exit'; exit 14; }
           case "$iteration" in
               7) v6=yes;; # A default route alone does not make IPv6 usable.
               8) global6=yes; v6route='utun3 fe80::1%utun3';;
               9) isHome=no; v6route='en0 fe80::1%en0';;
           esac;;
        10) [ "$live" = yes ] && grep -q '^road ' ready || exit 7
           isHome=yes; v6=yes;;
        11) [ "$live" = yes ];;
        12) [ "$live" = no ] && grep -q '^home ' ready && grep -q AAAA calls || exit 9
           [ "$old" != "$(cat ready)" ]; echo cccccccccccccccc >proof;;
        13) [ "$live" = yes ] && grep -q '^road ' ready || exit 10;;
        14) :;;
        15) [ "$live" = no ] || exit 12; routeOK=no;;
        16) [ "$live" = yes ] && grep -q '^road ' ready || exit 13; touch stop;;
        *) exit 20;;
    esac
}
publish road
handoff
[ "$iteration" = 16 ]
echo 'PASS: stable home with linked PF, changed revision, missing permission, IPv4 home, silent loss, road, IPv6 home, revocation and route conflict'
