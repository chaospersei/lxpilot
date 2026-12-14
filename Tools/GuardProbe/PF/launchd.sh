# Included by value in live.py after creation of the private root-owned directory.
fault=${fault:-none}
memory_test() { [ "$fault" = memory ] || [ "$fault" = dual ]; }
release_from_memory() {
    "$pf" -a "$a" -F rules >/dev/null 2>&1 || :
    "$pf" -X "$token" >/dev/null 2>&1 || return 1
    printf '%s\n' "$1" >"$dir/released"
}
# Separate from the launchd job. Hold the token in memory until the observer
# confirms that the first process has died. An early exit releases it directly.
hold_token() {
    trap - EXIT
    trap '' HUP
    exec 3<>"$dir/channel"
    : >"$dir/listening"
    while IFS= read -r -t 12 line <&3; do
        case "$line" in
            *Token*)
                token=${line##*[!0-9]}
                case "$token" in ''|*[!0-9]*) exit 61;; esac
                trap 'if [ ! -f "$dir/lease" ]; then "$pf" -a "$a" -F rules; "$pf" -X "$token"; fi' EXIT
                if memory_test; then
                    if [ "$fault" = dual ]; then
                        # The child inherits the token by fork, never via a file or argument.
                        (
                            trap - EXIT
                            trap '' HUP
                            : >"$dir/reserve"
                            sleep 10
                            release_from_memory reserve
                        ) </dev/null >/dev/null 2>&1 &
                        reserve=$!
                        for step in $(seq 1 30); do
                            [ ! -f "$dir/reserve" ] || break
                            sleep .05
                        done
                        [ -f "$dir/reserve" ] || exit 73
                        trap - EXIT
                        : >"$dir/armed"
                        wait "$reserve"
                    else
                        : >"$dir/armed"
                        sleep 10
                        release_from_memory holder
                        trap - EXIT
                    fi
                    return 0
                fi
                : >"$dir/armed"
                for pass in $(seq 1 90); do
                    if [ -f "$dir/persist" ]; then
                        printf 'Token : %s\n' "$token" >"$dir/staged"
                        mv "$dir/staged" "$dir/lease"
                        trap - EXIT
                        return 0
                    fi
                    sleep .1
                done
                exit 62
                ;;
        esac
    done
    exit 63
}
unload_probe() {
    if launchctl print "$target" >/dev/null 2>&1; then
        launchctl bootout "$target" || return 1
    fi
    for attempt in 1 2 3 4 5; do
        if ! launchctl print "$target" >/dev/null 2>&1; then
            rm -f "$dir/job.plist" "$dir/controller" "$dir/first" "$dir/second" "$dir/snapshot" "$dir/token-copy"
            rm -f "$dir/policy" "$dir/released" "$dir/counters"
            rm -f "$dir/reserve" "$dir/channel" "$dir/listening" "$dir/armed" "$dir/persist" "$dir/staged"
            rm -f "$dir/failed" "$dir/interrupted"
            rmdir "$dir/again" 2>/dev/null || :
            return 0
        fi
        sleep 1
    done
    return 1
}
check_block() {
    [ ! -e "$dir/lease" ] && [ ! -e "$dir/token-copy" ] && [ ! -e "$dir/staged" ] || exit 74
    status | grep -q '^Status: Enabled'
    [ "$("$pf" -a "$a" -sr)" = "$(cat "$dir/snapshot")" ] || exit 75
}
check_memory_release() {
    for tick in $(seq 1 40); do
        [ ! -d "$dir/active" ] || break
        sleep .1
    done
    [ -d "$dir/active" ] && [ -f "$dir/armed" ] || exit 76
    sleep 2
    check_block
    first=$(cat "$dir/first")
    case "$first" in ''|*[!0-9]*) exit 77;; esac
    [ "$first" -gt 1 ] && [ "$holder" -gt 1 ] && [ "$first" != "$holder" ] || exit 78
    info=$(launchctl print "$target")
    [ "$first" = "$(printf '%s\n' "$info" | awk '$1=="pid" && $2=="=" {print $3; exit}')" ] || exit 79
    [ "$(ps -p "$holder" -o ppid= | tr -d ' ')" = "$$" ] || exit 80
    expected=holder
    if [ "$fault" = dual ]; then
        [ -f "$dir/reserve" ] || exit 81
        expected=reserve
        kill -KILL "$first" "$holder"
        rc=0
        wait "$holder" || rc=$?
        [ "$rc" = 137 ] || exit 82
        echo "Holder terminated with SIGKILL, exit=$rc"
    else
        kill -KILL "$first"
    fi
    sleep .3
    info=$(launchctl print "$target")
    if printf '%s\n' "$info" | grep -Eq '^[[:space:]]*pid = [0-9]'; then exit 83; fi
    printf '%s\n' "$info" | grep -E 'runs =|last exit|last terminating' || :
    check_block
    mv "$dir/active" "$dir/dead"
    echo "Controller absent, PF enabled, rules intact, no token files"
    sleep 4
    check_block
    "$pf" -a "$a" -vvsr | grep -E 'block drop|Packets:' || :
    mv "$dir/dead" "$dir/done"
    for tick in $(seq 1 65); do
        [ ! -s "$dir/released" ] || break
        sleep .1
    done
    if [ "$fault" = memory ]; then wait "$holder"; fi
    [ "$(cat "$dir/released")" = "$expected" ] || exit 84
    disabled && [ -z "$("$pf" -a "$a" -sr)" ] && [ "$before" = "$("$pf" -sr)" ] || exit 85
    echo "PF token released from memory by $expected; PF disabled, anchor empty, main unchanged"
    unload_probe
    echo "$target unloaded"
}
run_service() {
    mode=$1
    label="local.lxpilot.probe.$name.$mode"
    target="system/$label"
    if launchctl print "$target" >/dev/null 2>&1; then exit 31; fi
    cat > "$dir/controller" <<'WORKER'
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
umask 077
cd "$1"
verify() {
    if [ "$3" = live ]; then
        pfctl -s info 2>/dev/null | grep -q '^Status: Enabled'
        [ "$(pfctl -a "$2" -sr)" = "$(cat snapshot)" ]
        cmp -s lease token-copy
    fi
}
if [ ! -f first ]; then
    # Reserve the first attempt before any mutation. A restart must never acquire another token.
    echo "$$" >first
    if [ "$3" = live ] && [ "$4" = yes ]; then
        [ ! -e lease ] && [ -z "$(pfctl -a "$2" -sr)" ] || exit 41
        pfctl -s info | grep -q '^Status: Disabled'
        pfctl -a "$2" -f - <policy
        pfctl -a "$2" -sr >snapshot
        [ "$(grep -c 'block drop out quick on lo0 ' snapshot)" = 4 ]
        pfctl -s info | grep -q '^Status: Disabled'
        if [ "$5" = volatile ] || [ "$5" = memory ] || [ "$5" = dual ]; then
            [ -p channel ] && [ -f listening ] || exit 64
            pfctl -E >channel 2>&1
            for pass in $(seq 1 30); do
                [ ! -f armed ] || break
                sleep .1
            done
            [ -f armed ] && [ ! -e lease ] && [ ! -e token-copy ] && [ ! -e staged ] || exit 65
            pfctl -s info | grep -q '^Status: Enabled'
            mkdir active
            if [ "$5" != volatile ]; then
                # Remain alive until the observer injects the failure.
                sleep 16; exit 86
            fi
            sleep 2
            [ ! -e lease ] && [ ! -e token-copy ] && [ ! -e staged ] || exit 66
            mv active dead
            kill -KILL "$$"
            exit 67
        fi
        pfctl -E >lease 2>&1
        if [ "$5" = activation ]; then
            mkdir dead
            kill -KILL "$$"
        fi
        grep -Eq 'Token.*[0-9]+$' lease
        cp lease token-copy
    fi
    verify "$@"
    mkdir active
    sleep 2
    mv active dead
    kill -KILL "$$"
fi
pending=dead
if [ "$3" = live ]; then
    case "$5" in
        activation|volatile)
            [ ! -e token-copy ] || exit 51
            grep -Eq 'Token.*[0-9]+$' lease
            cp lease token-copy
            ;;
        twice)
            if [ ! -f interrupted ]; then
                echo "$$" >interrupted
                mv dead again
                kill -KILL "$$"
            fi
            pending=again
            ;;
        unavailable)
            echo "$$" >>failed
            exit 52
            ;;
    esac
fi
[ ! -f second ] || exit 0
echo "$$" >second
verify "$@"
mv "$pending" resumed
for i in 1 2 3 4; do
    sleep 1
    verify "$@"
done
mv resumed done
if [ "$3" = live ] && [ "$4" = yes ]; then
    # Let any in-flight measurement finish before releasing the inherited lease.
    sleep 2
    verify "$@"
    pfctl -a "$2" -vvsr >counters
    token=$(awk '/Token/ {print $NF; exit}' lease)
    case "$token" in ''|*[!0-9]*) exit 42;; esac
    pfctl -a "$2" -F rules
    pfctl -X "$token"
    rm lease
    echo "$$" >released
fi
WORKER
    keep='<dict><key>SuccessfulExit</key><false/></dict>'
    if [ "$mode" = live ] && memory_test; then keep='<false/>'; fi
    cat > "$dir/job.plist" <<PLIST
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array><string>/bin/sh</string><string>$dir/controller</string><string>$dir</string><string>$a</string><string>$mode</string><string>$managed</string><string>$fault</string></array>
<key>RunAtLoad</key><true/>
<key>KeepAlive</key>$keep
<key>ThrottleInterval</key><integer>6</integer>
</dict></plist>
PLIST
    plutil -lint "$dir/job.plist"
    if [ "$mode" = live ] && { [ "$fault" = volatile ] || memory_test; }; then
        mkfifo -m 600 "$dir/channel"
        ( hold_token ) </dev/null >/dev/null 2>&1 &
        holder=$!
        for pass in $(seq 1 30); do
            [ ! -f "$dir/listening" ] || break
            sleep .1
        done
        [ -f "$dir/listening" ] || exit 68
    fi
    launchctl bootstrap system "$dir/job.plist"
    if [ "$mode" = live ] && memory_test; then
        check_memory_release
        return 0
    fi
    first= second= gap=0
    for n in $(seq 1 95); do
        [ ! -d "$dir/done" ] || break
        info=$(launchctl print "$target")
        pid=$(printf '%s\n' "$info" | awk '$1=="pid" && $2=="=" {print $3; exit}')
        if [ -d "$dir/active" ] && [ -n "$pid" ] && [ "$pid" = "$(cat "$dir/first")" ]; then first=$pid; fi
        if [ -d "$dir/dead" ] && [ -z "$pid" ]; then
            if [ "$mode" = live ] && [ "$fault" = volatile ] && [ "$gap" = 0 ]; then
                [ -n "$first" ] && [ -f "$dir/armed" ] || exit 69
                sleep 1
                info=$(launchctl print "$target")
                if printf '%s\n' "$info" | grep -Eq '^[[:space:]]*pid = [0-9]'; then exit 70; fi
                [ ! -e "$dir/lease" ] && [ ! -e "$dir/token-copy" ] && [ ! -e "$dir/staged" ] || exit 71
                status | grep -q '^Status: Enabled'
                [ "$("$pf" -a "$a" -sr)" = "$(cat "$dir/snapshot")" ]
                echo "Controller absent; PF enabled; four rules intact; no token files"
                : >"$dir/persist"
                wait "$holder"
                grep -Eq 'Token.*[0-9]+$' "$dir/lease" || exit 72
                echo "Original token persisted after crash"
            fi
            gap=1
            if [ "$mode" = live ] && [ "$fault" = activation ] && [ -z "$first" ]; then
                first=$(cat "$dir/first")
                [ ! -e "$dir/token-copy" ] || exit 53
            fi
        fi
        if [ -d "$dir/resumed" ] && [ -n "$pid" ] && [ "$pid" = "$(cat "$dir/second")" ]; then second=$pid; fi
        if [ "$mode" = live ] && { [ -d "$dir/active" ] || [ -d "$dir/dead" ] || [ -d "$dir/again" ] || [ -d "$dir/resumed" ]; }; then
            status | grep -q '^Status: Enabled'
            [ "$("$pf" -a "$a" -sr)" = "$(cat "$dir/snapshot")" ]
        fi
        if [ "$mode" = live ] && [ "$fault" = unavailable ] && [ "$n" = 70 ]; then
            [ "$gap" = 1 ] && [ -n "$first" ] && [ ! -e "$dir/released" ] || exit 54
            [ "$(awk 'END {print NR}' "$dir/failed")" -ge 2 ] || exit 55
            echo "Failed recovery PIDs: $(cat "$dir/failed")"
            launchctl print "$target" | grep -E 'runs =|last exit' || :
            "$pf" -a "$a" -vvsr | grep -E 'block drop|Packets:' || :
            mv "$dir/dead" "$dir/done"
            return 0
        fi
        sleep .2
    done
    if [ "$mode" = live ] && [ "$fault" = twice ]; then
        middle=$(cat "$dir/interrupted")
        [ -n "$middle" ] && [ "$first" != "$middle" ] && [ "$middle" != "$second" ] || exit 56
        echo "Second SIGKILL PID=$middle"
    fi
    if [ "$mode" = live ] && [ "$managed" = yes ]; then
        for n in $(seq 1 20); do
            [ ! -f "$dir/released" ] || break
            sleep .2
        done
        [ "$second" = "$(cat "$dir/released")" ] && [ ! -e "$dir/lease" ] || exit 43
        disabled && [ -z "$("$pf" -a "$a" -sr)" ] && [ "$before" = "$("$pf" -sr)" ] || exit 44
        grep -E 'block drop|Packets:' "$dir/counters"
        echo "Controller $second released original token and cleared anchor before watchdog"
    fi
    echo "$mode launchd: first=$first gap=$gap second=$second"
    launchctl print "$target" | grep -E 'runs =|last exit|last terminating' || :
    [ -d "$dir/done" ] && [ -n "$first" ] && [ -n "$second" ] && [ "$first" != "$second" ] && [ "$gap" = 1 ] || exit 32
    unload_probe
    echo "$target unloaded"
}
target="system/local.lxpilot.probe.$name.dry"
trap 'unload_probe || :; rmdir "$dir"/active "$dir"/dead "$dir"/resumed "$dir"/done "$dir" 2>/dev/null || :' EXIT
( trap - EXIT; trap '' HUP; sleep 24; if [ -d "$dir" ] && [ "$(stat -f %u "$dir")" = 0 ] && [ ! -d "$dir/live" ]; then unload_probe; rmdir "$dir"/active "$dir"/dead "$dir"/resumed "$dir"/done "$dir" 2>/dev/null || :; fi ) </dev/null >/dev/null 2>&1 &
run_service dry
rmdir "$dir/done"
disabled && [ "$before" = "$("$pf" -sr)" ] || exit 33
inspect -sr
inspect -sn
mkdir "$dir/live"
target="system/local.lxpilot.probe.$name.live"
emergency() {
    unload_probe || :
    rollback
    rmdir "$dir/live" "$dir"
}
trap emergency EXIT
start=$(date +%s)
( trap - EXIT; trap '' HUP; sleep 22; if [ -d "$dir/live" ] && [ "$(stat -f %u "$dir")" = 0 ]; then emergency; fi ) </dev/null >/dev/null 2>&1 &
if [ "$managed" = yes ]; then
    printf '%s\n' "$rules" >"$dir/policy"
    run_service live
    if [ "$fault" = unavailable ]; then
        for n in $(seq 1 16); do
            [ -d "$dir" ] || break
            sleep 1
        done
        [ ! -d "$dir" ] || exit 57
        trap - EXIT
        disabled && [ -z "$("$pf" -a "$a" -sr)" ] && [ "$before" = "$("$pf" -sr)" ] || exit 58
        if launchctl print "$target" >/dev/null 2>&1; then exit 59; fi
        echo "Independent watchdog verified after $(($(date +%s) - start))s, job removed, PF disabled, anchor empty, main unchanged"
        exit 0
    fi
    rmdir "$dir/done" "$dir/live" "$dir"
    trap - EXIT
    if memory_test; then
        echo "Memory recovery completed in $(($(date +%s) - start))s"
        exit 0
    fi
    echo "Managed service completed in $(($(date +%s) - start))s; fallback not needed"
    exit 0
fi
printf '%s\n' "$rules" | "$pf" -a "$a" -f - 2>/dev/null
"$pf" -a "$a" -sr >"$dir/snapshot"
[ "$(grep -c 'block drop out quick on lo0 ' "$dir/snapshot")" = 4 ]
disabled || exit 34
"$pf" -E >"$dir/lease" 2>&1
grep -Eq 'Token.*[0-9]+$' "$dir/lease"
cp "$dir/lease" "$dir/token-copy"
run_service live
"$pf" -a "$a" -vvsr | grep -E 'block drop|Packets:' || :
for n in $(seq 1 26); do
    [ -d "$dir" ] || break
    sleep 1
done
[ ! -d "$dir" ] || exit 35
trap - EXIT
disabled && [ -z "$("$pf" -a "$a" -sr)" ] && [ "$before" = "$("$pf" -sr)" ] || exit 36
if launchctl print "$target" >/dev/null 2>&1; then exit 37; fi
echo "Watchdog verified after $(($(date +%s) - start))s: PF disabled; anchor empty; main rules unchanged"
exit 0
