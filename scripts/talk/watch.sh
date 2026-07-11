#!/usr/bin/env sh
# watch.sh — Background watcher for agent-talk sessions.
#
# Monitors messages.log for new messages and prints one line per message to
# stdout as they arrive (fire-attention mechanism for FR-008, FR-011, NFR-001).
# Designed to be invoked by the Claude Code Monitor tool, which feeds each
# stdout line to the calling agent as a separate notification.
#
# Usage:  watch.sh <pair_code> [<start_seq>] [<own_role>]
#
# Arguments:
#   pair_code — session identifier (required); must match an existing session
#               directory under TALK_SESSIONS_BASE.
#   start_seq — only emit messages with sequence_number > start_seq (default 0;
#               must be a non-negative integer).  Pass 1 after /talk:connect or
#               /talk:new so the opening message (seq=1) is not re-emitted.
#   own_role  — optional: "initiator" or "peer", identifying which side is
#               running this watcher. When set, messages whose sender equals
#               own_role are NOT emitted to stdout (the caller already knows
#               its own outgoing content — re-delivering it as a notification
#               burns context tokens for no benefit). The sequence pointer
#               still advances past self-authored messages so they are not
#               re-evaluated on every poll. Omit (or pass "") to disable
#               filtering and emit every message regardless of sender.
#
# stdout format (one line per event — Monitor tool receives each as a notification):
#   Normal message : [<sender>] <content>
#   Session ended  : [Session Ended] Phiên chat đã kết thúc.
#
# stderr: diagnostic messages (watch strategy, warnings, errors).
#         stdout is reserved exclusively for the event stream.
#
# Exit codes:
#   0 — session_ended sentinel detected; watcher self-terminated cleanly.
#   1 — argument or session validation error.
#
# Detection order (SD §6.3 D3):
#   1. fswatch   (macOS / Linux; preferred — OS-level event)
#   2. inotifywait (Linux inotify)
#   3. polling fallback: sleep 0.15s between checks (< 200ms ceiling, NFR-001)
#
# On this dev machine neither fswatch nor inotifywait is installed, so the
# polling fallback is the active and fully-tested code path.
#
# Error convention: same as connect.sh / send.sh — talk_fail() from errors.sh
# writes "[ERR_TALK_*] <Vietnamese message>" to stderr and exits 1.
#
# Honors $TALK_SESSIONS_BASE env var (default: ~/.claude/talk-sessions).
#
# All identifiers, comments, and stderr diagnostic messages are in English.
# stdout user-facing strings are in Vietnamese (SD §9.2 style).

set -u  # treat unset variables as errors

# ---------------------------------------------------------------------------
# Locate lib directory relative to this script.
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)" || {
    printf 'watch.sh: cannot determine script directory\n' >&2
    exit 1
}
LIB_DIR="$SCRIPT_DIR/lib"

# Source required library: errors.sh provides talk_fail() and ERR_TALK_* codes.
if [ ! -f "$LIB_DIR/errors.sh" ]; then
    printf 'watch.sh: errors.sh not found at %s\n' "$LIB_DIR" >&2
    exit 1
fi
. "$LIB_DIR/errors.sh"

# Override the TERM/INT traps that errors.sh installed.  errors.sh sets
# `trap '_talk_exit_cleanup' EXIT INT TERM` — the cleanup function does NOT
# call exit, so receiving SIGTERM would run _talk_exit_cleanup and then
# resume the polling loop (the watcher would never die from kill $pid).
# We override: SIGTERM/SIGINT → exit 0, which triggers the EXIT trap
# (running _talk_exit_cleanup for temp-file removal) and then the process
# actually terminates.  This is required for the Monitor tool (and tests)
# to be able to stop the watcher via kill $pid.
trap 'exit 0' TERM INT

# ---------------------------------------------------------------------------
# Validate arguments
# ---------------------------------------------------------------------------
pair_code="${1:-}"
start_seq="${2:-0}"
own_role="${3:-}"

if [ -z "$pair_code" ]; then
    printf 'watch.sh: pair_code is required\n' >&2
    printf 'Usage: watch.sh <pair_code> [<start_seq>] [<own_role>]\n' >&2
    exit 1
fi

# start_seq must be a non-negative integer
case "$start_seq" in
    ''|*[!0-9]*)
        printf 'watch.sh: start_seq must be a non-negative integer, got "%s"\n' "$start_seq" >&2
        exit 1
        ;;
esac

# own_role, if given, must be "initiator" or "peer"
case "$own_role" in
    ''|initiator|peer) ;;
    *)
        printf 'watch.sh: own_role must be "initiator" or "peer", got "%s"\n' "$own_role" >&2
        exit 1
        ;;
esac

sessions_base="${TALK_SESSIONS_BASE:-$HOME/.claude/talk-sessions}"
session_dir="${sessions_base}/${pair_code}"
messages_log="${session_dir}/messages.log"

# Validate session directory exists (ERR_TALK_SESSION_NOT_FOUND, SD §12.2)
if ! test -d "$session_dir"; then
    talk_fail "$ERR_TALK_SESSION_NOT_FOUND" \
        "Không tìm thấy phiên chat với pair code '${pair_code}'. Kiểm tra lại code hoặc hỏi bên kia."
fi

# ---------------------------------------------------------------------------
# Detect watch strategy and log to stderr (stdout is reserved for event stream)
# ---------------------------------------------------------------------------
if command -v fswatch > /dev/null 2>&1; then
    WATCH_STRATEGY="fswatch"
elif command -v inotifywait > /dev/null 2>&1; then
    WATCH_STRATEGY="inotifywait"
else
    WATCH_STRATEGY="poll"
fi
printf 'watch.sh: strategy="%s" pair_code="%s" start_seq=%s own_role="%s"\n' \
    "$WATCH_STRATEGY" "$pair_code" "$start_seq" "$own_role" >&2

# ---------------------------------------------------------------------------
# State variables (global; updated by _process_new_lines)
#   last_seq  — sequence_number of the last message emitted to stdout.
#               Starts at start_seq; only messages with seq > last_seq are emitted.
#   last_line — number of lines in messages.log already consumed (including
#               skipped/corrupted lines). Allows the next poll to read only
#               truly new lines via awk "NR > last_line".
# ---------------------------------------------------------------------------
last_seq="$start_seq"
last_line=0

# ---------------------------------------------------------------------------
# _process_new_lines: read any new lines added to messages.log since last poll,
# emit one stdout line per message, and update last_seq / last_line.
# Calls exit 0 on session_ended sentinel (never returns for that case).
#
# Deliberately NOT run in a subshell (called with plain function syntax, not
# via pipes) so that assignments to last_seq / last_line persist in the caller.
# ---------------------------------------------------------------------------
_process_new_lines() {
    # Handle missing messages.log gracefully (race with session directory setup)
    if [ ! -f "$messages_log" ]; then
        printf 'watch.sh: messages.log not found for "%s", will retry\n' "$pair_code" >&2
        return 0
    fi

    # Count total lines currently in the file.
    # "awk 'END{print NR}'" is portable and handles files with no trailing newline.
    local total_lines
    total_lines=$(awk 'END{print NR}' "$messages_log" 2>/dev/null)
    total_lines="${total_lines:-0}"

    # Nothing new to process
    if [ "$total_lines" -le "$last_line" ]; then
        return 0
    fi

    # Write new lines to a temp file so we can read them without a pipe
    # (piped while-read creates a subshell and would lose last_seq / last_line).
    local tmp_lines
    tmp_lines=$(mktemp "${TMPDIR:-/tmp}/watch_tmp_XXXXXX" 2>/dev/null)
    if [ -z "$tmp_lines" ]; then
        printf 'watch.sh: mktemp failed — skipping this poll cycle\n' >&2
        return 0
    fi

    # Extract only lines beyond what we have already processed.
    awk "NR > $last_line" "$messages_log" > "$tmp_lines" 2>/dev/null

    if [ ! -s "$tmp_lines" ]; then
        rm -f "$tmp_lines"
        return 0
    fi

    # Process each new line.  _counter tracks how many lines we read from
    # tmp_lines so that last_line can be advanced by exactly that many,
    # regardless of how many were skipped (corrupted / already-delivered).
    local _counter=0

    while IFS= read -r raw_line; do
        _counter=$((_counter + 1))

        # Skip blank lines (should not appear in NDJSON but be defensive)
        [ -z "$raw_line" ] && continue

        # Validate JSON: jq -e exits non-zero for invalid JSON
        if ! printf '%s' "$raw_line" | /usr/bin/jq -e '.' > /dev/null 2>&1; then
            printf 'watch.sh: warning — unparseable NDJSON at line %d in session "%s", skipping\n' \
                "$((last_line + _counter))" "$pair_code" >&2
            continue
        fi

        # Extract sequence_number
        local seq_num
        seq_num=$(printf '%s' "$raw_line" | /usr/bin/jq -r '.sequence_number // empty' 2>/dev/null)
        case "${seq_num:-x}" in
            ''|*[!0-9]*)
                printf 'watch.sh: warning — missing/invalid sequence_number at line %d in session "%s"\n' \
                    "$((last_line + _counter))" "$pair_code" >&2
                continue
                ;;
        esac

        # Skip messages already delivered (seq <= last_seq from a previous poll
        # or pre-existing in the file before start_seq cutoff)
        if [ "$seq_num" -le "$last_seq" ]; then
            continue
        fi

        # Check message type
        local msg_type
        msg_type=$(printf '%s' "$raw_line" | /usr/bin/jq -r '.type // "null"' 2>/dev/null)

        if [ "$msg_type" = "session_ended" ]; then
            # Sentinel row: emit termination line, clean up, and exit this process.
            # Do NOT process any further lines (SD §10.8 says stop here).
            rm -f "$tmp_lines"
            printf '[Session Ended] Phiên chat đã kết thúc.\n'
            exit 0
        fi

        # Normal message: emit one stdout line per message (SD §10.8, FR-008)
        local sender content
        sender=$(printf '%s' "$raw_line" | /usr/bin/jq -r '.sender // "unknown"' 2>/dev/null)

        # Self-echo filter: skip messages authored by this same side. The
        # caller already knows what it just sent — re-delivering it as a
        # notification is pure noise and burns context tokens for nothing.
        # Still advance last_seq so this line isn't re-evaluated every poll.
        if [ -n "$own_role" ] && [ "$sender" = "$own_role" ]; then
            last_seq="$seq_num"
            continue
        fi

        content=$(printf '%s' "$raw_line" | /usr/bin/jq -r '.content // ""' 2>/dev/null)
        printf '[%s] %s\n' "$sender" "$content"
        last_seq="$seq_num"

    done < "$tmp_lines"

    # Advance line pointer by however many lines we read from tmp_lines
    last_line=$((last_line + _counter))
    rm -f "$tmp_lines"
}

# ---------------------------------------------------------------------------
# Main watch loop — strategy-specific, but all paths call _process_new_lines
# in the same shell (not a subshell) so last_seq / last_line updates persist.
#
# Notes:
#  - DO NOT add & / nohup / extra backgrounding here: the Monitor tool itself
#    runs this whole script non-blockingly; adding backgrounding inside would
#    break Monitor's process-lifecycle tracking.
#  - fswatch / inotifywait branches are included for portability (SD D3) but
#    are not the active code path on this dev machine (neither tool installed).
# ---------------------------------------------------------------------------
case "$WATCH_STRATEGY" in
    fswatch)
        # fswatch -1 waits for one file change event then exits; loop restarts it.
        # Running inside "while cmd; do ... done" (not a pipe) keeps variable scope.
        while fswatch -1 "$messages_log" > /dev/null 2>&1; do
            _process_new_lines
        done
        # fswatch exited unexpectedly (e.g., tool removed, path gone) — fall through
        printf 'watch.sh: fswatch exited unexpectedly, falling back to poll\n' >&2
        while true; do
            _process_new_lines
            sleep 0.15
        done
        ;;

    inotifywait)
        # inotifywait -e modify -q exits after the first modify event.
        while inotifywait -e modify -q "$messages_log" > /dev/null 2>&1; do
            _process_new_lines
        done
        printf 'watch.sh: inotifywait exited unexpectedly, falling back to poll\n' >&2
        while true; do
            _process_new_lines
            sleep 0.15
        done
        ;;

    poll|*)
        # Polling fallback: sleep 0.15s between checks.
        # 0.15s < 200ms ceiling specified in SD D3 / NFR-001.
        # First iteration runs immediately (no leading sleep) so a message that
        # already exists at startup is delivered without any delay.
        while true; do
            _process_new_lines
            sleep 0.15
        done
        ;;
esac
