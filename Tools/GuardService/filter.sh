# Sourced only from the verified session directory. The private anchor holds
# the policy. A separate, random call site contains no pass/block rules.
pf_names() {
    case "$id" in ''|*[!0-9a-f]*) return 1;; esac
    [ "${#id}" = 16 ] || return 1
    link="com.apple/000.lxpilot.$id"
    anchor="dev.lxpilot/g$id"
    if [ -f filter.layout ] && [ "$(cat filter.layout)" = linked ]; then
        # A multi-component absolute call can be reduced to the leaf by pfctl.
        # Keep the entire private name in a single component.
        anchor="dev.lxpilot.g$id"
    fi
}

pf_status() {
    info=$(pfctl -s info 2>/dev/null) || return 1
    case "$info" in
        'Status: Enabled '*) echo enabled;;
        'Status: Disabled '*) echo disabled;;
        *) return 1;;
    esac
}

# A flushed lab/session anchor can survive as an empty name on macOS.
# Only skip our own empty predecessors, never skip an unknown earlier child.
pf_first() {
    parent=${1%/*}
    children=$(pfctl -a "$parent" -s Anchors 2>/dev/null) || return 1
    earlier=$(printf '%s\n' "$children" | awk -v ours="${1#*/}" '
        NF { sub(/^(com[.]apple|dev[.]lxpilot)\//, "", $1); if ($1 < ours) print $1 }') || return 1
    [ -n "$earlier" ] || return 0
    while IFS= read -r child; do
        printf '%s\n' "$parent/$child" | grep -Eq '^(com[.]apple/000[.]lxpilot[.]|dev[.]lxpilot/g)[0-9a-f]{16}$' || return 1
        pf_empty "$parent/$child" || return 1
    done <<EOF
$earlier
EOF
}

# Require an unconditional call before any potentially terminal filter rule.
# Other services can add/remove their own rules AFTER this call while we run.
pf_layout() {
    main=$(pfctl -sr 2>/dev/null) || return 1
    first=$(printf '%s\n' "$main" | awk '!/^scrub(-anchor)? / && NF {print; exit}')
    case "$first" in
        'anchor "dev.lxpilot/*" all'|'anchor "dev.lxpilot/*" out all')
            pf_first "dev.lxpilot/g$id" || return 1
            echo direct;;
        'anchor "com.apple/*" all'|'anchor "com.apple/*" out all')
            pf_first "$link" || return 1
            echo linked;;
        *) return 1;;
    esac
}

pf_empty() {
    for query in -sr -sn; do
        contents=$(pfctl -a "$1" "$query" 2>/dev/null) || return 1
        [ -z "$contents" ] || return 1
    done
    contents=$(pfctl -a "$1" -s Anchors 2>/dev/null) || return 1
    [ -z "$contents" ]
}

pf_plan() {
    pf_names || return 1
    pf_status >filter.initial || return 1
    pf_layout >filter.layout || return 1
    pf_names || return 1
    pf_empty "$anchor" || return 1
    if [ "$(cat filter.layout)" = linked ]; then
        pf_empty "$link" || return 1
        printf 'anchor "/%s" out\n' "$anchor" >call.pf || return 1
        printf 'anchor "/%s" out all\n' "$anchor" >call.expected || return 1
        parsed=$(pfctl -nv -a "$link" -R -f call.pf 2>/dev/null) || return 1
        [ "$parsed" = "$(cat call.expected)" ] || return 1
    fi
}

pf_linked() {
    # Called from handoff's health checks. Keep the rule text out of controller state.
    local current
    [ "$(pf_layout)" = "$(cat filter.layout)" ] || return 1
    if [ -f call.pf ]; then
        current=$(pfctl -a "$link" -sr 2>/dev/null) || return 1
        [ "$current" = "$(cat call.expected)" ] || return 1
    fi
}

pf_connect() {
    [ "$(pf_status)" = "$(cat filter.initial)" ] && [ "$(pf_layout)" = "$(cat filter.layout)" ] || return 1
    if [ -f call.pf ]; then
        pf_empty "$link" || return 1
        : >call.owned
        pfctl -a "$link" -R -f call.pf >/dev/null 2>&1 || return 1
    fi
    pf_linked
}

pf_detach() {
    local current
    [ -f call.owned ] || return 0
    current=$(pfctl -a "$link" -sr 2>/dev/null) || return 1
    if [ -n "$current" ]; then
        [ "$current" = "$(cat call.expected)" ] || return 1
        pfctl -a "$link" -F rules >/dev/null 2>&1 || return 1
    fi
    pf_empty "$link"
}

# A shared filter stays under the original owner's control. No global toggles
# or reference changes when it was already enabled before this session.
pf_activation() {
    [ "$(pf_status)" = "$(cat filter.initial)" ] || return 1
    if [ "$(cat filter.initial)" = enabled ]; then
        : >shared
    else
        pfctl -E >lease 2>&1 || return 1
        grep -Eq 'Token.*[0-9]+$' lease || return 1
    fi
    [ "$(pf_status)" = enabled ]
}

# Existing states can skip newly attached block rules. Inspect in memory only.
# No state table dumps in the session directory, no state-kill operation.
pf_states_clear() {
    (set -o pipefail; pfctl -ss 2>/dev/null | "$D/LxGuardHome" --states "$D")
}
