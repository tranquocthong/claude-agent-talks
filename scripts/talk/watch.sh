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

# Remote mode (FR-016, FR-020, change-001): this machine holds a role token
# for the code, so messages come from talks-server via long-poll instead of
# the local messages.log. The remote loop runs further down, once the shared
# _emit_row function is defined.
. "$LIB_DIR/remote.sh"
WATCH_REMOTE=0
if talk_remote_has_record "$pair_code"; then
    if ! talk_remote_load_record "$pair_code"; then
        printf 'watch.sh: corrupt remote token record for "%s"\n' "$pair_code" >&2
        exit 1
    fi
    WATCH_REMOTE=1
fi

# Validate session directory exists (ERR_TALK_SESSION_NOT_FOUND, SD §12.2)
if [ "$WATCH_REMOTE" -eq 0 ] && ! test -d "$session_dir"; then
    talk_fail "$ERR_TALK_SESSION_NOT_FOUND" \
        "Không tìm thấy phiên chat với pair code '${pair_code}'. Kiểm tra lại code hoặc hỏi bên kia."
fi

# ---------------------------------------------------------------------------
# Detect watch strategy and log to stderr (stdout is reserved for event stream)
# ---------------------------------------------------------------------------
if [ "$WATCH_REMOTE" -eq 1 ]; then
    WATCH_STRATEGY="remote-longpoll"
elif command -v fswatch > /dev/null 2>&1; then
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
# _emit_row <raw_ndjson_row> <location_label>
#
# Shared by the local and remote paths so both honour the same stdout
# contract (CF-001): one "[<sender>] <content>" line per message, the
# "[Session Ended] ..." line + exit 0 on the sentinel, self-echo filtered.
# Updates the global last_seq. Never runs in a subshell.
# ---------------------------------------------------------------------------
_emit_row() {
    local raw_line="$1"
    local where="$2"

    # Validate JSON: jq -e exits non-zero for invalid JSON
    if ! printf '%s' "$raw_line" | "$_JQ" -e '.' > /dev/null 2>&1; then
        printf 'watch.sh: warning — unparseable NDJSON at %s in session "%s", skipping\n' \
            "$where" "$pair_code" >&2
        return 0
    fi

    local seq_num
    seq_num=$(printf '%s' "$raw_line" | "$_JQ" -r '.sequence_number // empty' 2>/dev/null)
    case "${seq_num:-x}" in
        ''|*[!0-9]*)
            printf 'watch.sh: warning — missing/invalid sequence_number at %s in session "%s"\n' \
                "$where" "$pair_code" >&2
            return 0
            ;;
    esac

    # Skip messages already delivered (seq <= last_seq from a previous poll
    # or pre-existing before the start_seq cutoff)
    if [ "$seq_num" -le "$last_seq" ]; then
        return 0
    fi

    local msg_type
    msg_type=$(printf '%s' "$raw_line" | "$_JQ" -r '.type // "null"' 2>/dev/null)

    if [ "$msg_type" = "session_ended" ]; then
        # Sentinel row: emit termination line, clean up, and exit this process.
        # Do NOT process any further lines (SD §10.8 says stop here).
        [ -n "${tmp_lines:-}" ] && rm -f "$tmp_lines"
        printf '[Session Ended] Phiên chat đã kết thúc.\n'
        exit 0
    fi

    local sender content
    sender=$(printf '%s' "$raw_line" | "$_JQ" -r '.sender // "unknown"' 2>/dev/null)

    # Self-echo filter: skip messages authored by this same side. The
    # caller already knows what it just sent — re-delivering it as a
    # notification is pure noise and burns context tokens for nothing.
    # Still advance last_seq so this row isn't re-evaluated.
    if [ -n "$own_role" ] && [ "$sender" = "$own_role" ]; then
        last_seq="$seq_num"
        return 0
    fi

    content=$(printf '%s' "$raw_line" | "$_JQ" -r '.content // ""' 2>/dev/null)
    printf '[%s] %s\n' "$sender" "$content"
    last_seq="$seq_num"
}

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

        _emit_row "$raw_line" "line $((last_line + _counter))"

    done < "$tmp_lines"

    # Advance line pointer by however many lines we read from tmp_lines
    last_line=$((last_line + _counter))
    rm -f "$tmp_lines"
}

# ---------------------------------------------------------------------------
# _watch_remote: long-poll talks-server forever (FR-020, SD D12).
#
# Each request waits up to 25 s server-side (Cloudflare cuts responses at
# ~100 s). Transient failures (network, 5xx, 429) back off 1 s -> 30 s and
# retry without exiting, so a tunnel blip does not kill the Monitor task.
# Permanent failures (403 bad token, 404 session gone) exit 1 with the
# server's ERR_TALK_* message.
# ---------------------------------------------------------------------------
_watch_remote() {
    local backoff=1
    local rows_file
    while true; do
        if talk_remote_call GET \
                "${TR_HOST}/v1/sessions/${pair_code}/messages?after=${last_seq}&wait=25" \
                "" "$TR_TOKEN" 40 && [ "$TR_STATUS" = "200" ]; then
            backoff=1
            rows_file=$(mktemp "${TMPDIR:-/tmp}/watch_rows_XXXXXX" 2>/dev/null) || {
                sleep 1
                continue
            }
            tmp_lines="$rows_file"
            printf '%s' "$TR_BODY" | "$_JQ" -c '.messages[]?' > "$rows_file" 2>/dev/null
            while IFS= read -r raw_line; do
                [ -z "$raw_line" ] && continue
                _emit_row "$raw_line" "remote row"
            done < "$rows_file"
            rm -f "$rows_file"
            tmp_lines=""
            continue
        fi

        case "$TR_STATUS" in
            401|403|404)
                talk_remote_fail "$TR_HOST"
                ;;
            429)
                printf 'watch.sh: rate limited by talks-server, retrying in 30s\n' >&2
                sleep 30
                ;;
            *)
                printf 'watch.sh: talks-server unreachable (HTTP %s), retrying in %ss\n' \
                    "$TR_STATUS" "$backoff" >&2
                sleep "$backoff"
                backoff=$((backoff * 2))
                [ "$backoff" -gt 30 ] && backoff=30
                ;;
        esac
    done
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
    remote-longpoll)
        _watch_remote
        ;;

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
