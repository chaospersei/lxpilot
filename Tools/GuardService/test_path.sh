#!/bin/sh
# Exercise the controller's actual path checks with synthetic route samples. No network access.
set -eu
source_file="$(dirname "$0")/controller.sh"
tmp=$(mktemp -d)
trap 'rm -f "$tmp/road" "$tmp/control" "$tmp/default" "$tmp/functions"; rmdir "$tmp"' EXIT
sed -n '/^road_path() {/,/^check_targets() {/p' "$source_file" | sed '$d' >"$tmp/functions"
cd "$tmp"
. ./functions
route() {
    [ -n "$gateway" ] || return 1
    printf 'gateway: %s\ninterface: %s\n' "$gateway" "$device"
}
dev() { printf '%s\n' "$device"; }
mode=session
device=en0
gateway=192.168.1.1
prepare_path
check_path
gateway=192.168.2.1
if same_path; then exit 1; fi
device=en1
if check_path; then exit 1; fi
prepare_path
check_path
gateway=
if prepare_path || same_path; then exit 1; fi
gateway=192.168.1.1
prepare_path
check_path
mode=probe
echo en0 >default
prepare_path
if check_path; then exit 1; fi
echo 'PASS: gateway change, new device, offline, recovery, immutable probe baseline'
