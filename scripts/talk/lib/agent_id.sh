#!/usr/bin/env sh
# agent_id.sh — stable per-session agent identity for agent-talk scripts.
#
# Problem: each separate Claude Code Bash-tool invocation spawns a FRESH
# shell process, so this script's own PID ($$) — and even a single level of
# $PPID — changes on every /talk:new, /talk:connect, /talk:send call. That
# makes both useless for a later invocation to recognise "was I the side
# that ran /talk:new earlier in this same session?" (needed by send.sh to
# self-identify as initiator vs peer without an explicit argument).
#
# Fix: walk up the process tree from $$ looking for the long-lived `claude`
# CLI process that is the root of this session/terminal, and use ITS pid as
# the stable identity. Verified empirically stable across separate Bash-tool
# invocations, regardless of how many intermediate shell/subshell layers sit
# between the current script and that root process (plain invocation,
# nested `bash -c`, or `bash script.sh`).
#
# Usage:
#   . /path/to/agent_id.sh
#   my_id="$(get_stable_agent_id)"

# Guard against double-sourcing
if [ -n "${_AGENT_ID_SH_LOADED:-}" ]; then
    return 0
fi
_AGENT_ID_SH_LOADED=1

# get_stable_agent_id: print a stable identifier for the current Claude Code
# session to stdout. Walks up the process tree (max 10 hops) looking for a
# process whose command name contains "claude". Falls back to $PPID (with a
# warning to stderr) if no such ancestor is found within the hop limit —
# less stable across separate invocations, but lets these scripts still run
# standalone outside a Claude Code session (e.g. manual testing).
get_stable_agent_id() {
    pid="$$"
    hops=0
    while [ "$hops" -lt 10 ]; do
        comm="$(ps -o comm= -p "$pid" 2>/dev/null)"
        case "$comm" in
            *claude*)
                printf '%s\n' "$pid"
                return 0
                ;;
        esac
        ppid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')"
        if [ -z "$ppid" ] || [ "$ppid" = "0" ] || [ "$ppid" = "$pid" ]; then
            break
        fi
        pid="$ppid"
        hops=$((hops + 1))
    done
    echo "get_stable_agent_id: no 'claude' ancestor process found within $hops hops; falling back to \$PPID ($PPID) — identity may not be stable across separate command invocations outside a Claude Code session" >&2
    printf '%s\n' "$PPID"
    return 1
}
