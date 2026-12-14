#!/bin/bash
# Test PF's kernel ruleset transactions, never its global switch or main rules.
# The unique top-level anchor is deliberately NOT attached to the packet path.
set -euo pipefail
export LC_ALL=C
anchor="dev.lxpilot.probe.$(/usr/bin/uuidgen)"
port=57981
rules="block drop out quick on lo0 inet proto { tcp udp } from 127.0.0.1 to 127.0.0.1 port $port
block drop out quick on lo0 inet6 proto { tcp udp } from ::1 to ::1 port $port"
printf '%s\n' "$rules" | /sbin/pfctl -nv -a "$anchor" -f -
if [[ "${1:-}" == --dry-run ]]; then exit 0; fi
if [[ "$#" != 1 || "$1" != --kernel ]]; then
    echo "Use --dry-run or --kernel" >&2
    exit 2
fi
# Only a fixed shell program with literal, validated inputs crosses the privilege boundary.
[[ "$anchor" =~ ^dev\.lxpilot\.probe\.[A-Fa-f0-9-]{36}$ ]]
/usr/bin/osascript - "$anchor" "$rules" <<'APPLESCRIPT'
on run argv
    set scriptText to "set -eu
export LC_ALL=C
a=$1
rules=$2
pf=/sbin/pfctl
status() { $pf -s info | /usr/bin/head -1; }
initial=$(status)
test -n \"$initial\"
before=$($pf -sr)
case \"$before\" in *'anchor \"*\"'*) exit 12;; esac
test -z \"$($pf -a \"$a\" -sr)\"
clear_probe() { $pf -a \"$a\" -F rules >/dev/null 2>&1; }
trap clear_probe EXIT
trap 'exit 1' HUP INT TERM
( trap '' HUP; /bin/sleep 10; clear_probe ) </dev/null >/dev/null 2>&1 &
printf '%s\\n' \"$rules\" | $pf -a \"$a\" -f -
loaded=$($pf -a \"$a\" -sr)
test \"$(printf '%s\\n' \"$loaded\" | /usr/bin/grep -c '^block drop out quick on lo0 ')\" = 4
clear_probe
test -z \"$($pf -a \"$a\" -sr)\"
trap - EXIT
test \"$before\" = \"$($pf -sr)\"
final=$(status)
test \"${initial%% for *}\" = \"${final%% for *}\"
printf '%s\\n' \"$initial\" \"$loaded\" 'Anchor empty. Main rules unchanged.' \"$final\""
    return do shell script ("/bin/sh -c " & quoted form of scriptText & " probe " & quoted form of (item 1 of argv) & " " & quoted form of (item 2 of argv)) with administrator privileges
end run
APPLESCRIPT
