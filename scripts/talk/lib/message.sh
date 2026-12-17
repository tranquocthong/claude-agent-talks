#!/usr/bin/env sh
# message.sh — NDJSON message appending for agent-talk sessions.
#
# Requires: errors.sh must be sourced before this file.
# Requires: jq (resolved from PATH, override with $_JQ), tail, date (POSIX-compatible), mkdir, rmdir.
#
# Provides:
#   append_message <session_id> <sender> <content> [<type>]
#       Append one NDJSON line to messages.log for the given session.
#       Determines the next sequence_number by reading the last line of the log.
#       Empty log file → sequence_number starts at 1.
#
#       bug-001: the ENTIRE read-last-seq -> compute-next-seq -> append
#       sequence runs inside one portable mkdir-based lock (see
#       _message_lock_acquire/_message_lock_release below), so
#       sequence_number stays unique and contiguous under genuine
#       concurrent callers. `mkdir` is atomic on POSIX filesystems (only
#       one caller can create a given directory name at a time), so this
#       works identically on macOS and Linux without depending on `flock`
#       being installed — the previous version only wrapped the final
#       write in `flock` (when available; this dev machine has none), and
#       never protected the read+increment portion at all, which is what
#       let concurrent callers compute the same "next seq".
#
#       Returns 0 on success, 1 on error.
#
# NDJSON schema per line:
#   {session_id, sender, timestamp, content, sequence_number, type}
#   - type: null for normal messages; "session_ended" for the sentinel row
#   - content: null when type="session_ended"
#
# All identifiers, comments, and messages are in English (project convention).

# Guard against double-sourcing
if [ -n "${_MESSAGE_SH_LOADED:-}" ]; then
    return 0
fi
_MESSAGE_SH_LOADED=1

_JQ="${_JQ:-$(command -v jq 2>/dev/null || printf /usr/bin/jq)}"

# ---------------------------------------------------------------------------
# _message_lock_acquire <lockdir>
#
# Atomically create <lockdir> as an advisory lock (mkdir fails with a
# non-zero exit if the directory already exists — this is the standard
# portable POSIX locking primitive, no external dependency required).
# Spins with a short sleep; if the lock is still held after ~5s, assumes
# the holder crashed without releasing it (stale lock) and force-reclaims
# it with a warning to stderr, mirroring the stale-tmp-file cleanup
# convention already used in errors.sh.
#
# Returns 0 once the lock directory is created by this call.
# ---------------------------------------------------------------------------
_message_lock_acquire() {
    local lockdir="$1"
    local max_attempts=100   # 100 * 0.05s = ~5s
    local attempt=0

    while ! mkdir "$lockdir" 2>/dev/null; do
        attempt=$((attempt + 1))
        if [ "$attempt" -ge "$max_attempts" ]; then
            printf 'append_message: lock at %s held > 5s — assuming stale, force-reclaiming\n' \
                "$lockdir" >&2
            rmdir "$lockdir" 2>/dev/null
            if mkdir "$lockdir" 2>/dev/null; then
                return 0
            fi
            printf 'append_message: failed to acquire lock at %s after force-reclaim\n' \
                "$lockdir" >&2
            return 1
        fi
        sleep 0.05
    done
    return 0
}

# _message_lock_release <lockdir>: release a lock acquired above.
_message_lock_release() {
    rmdir "$1" 2>/dev/null
}

# ---------------------------------------------------------------------------
# append_message: append one NDJSON message line to messages.log.
#
# Usage: append_message <session_id> <sender> <content> [<type>]
#
# Arguments:
#   session_id — pair_code (used to locate TALK_SESSIONS_BASE/<session_id>/messages.log)
#   sender     — "initiator" or "peer"
#   content    — message text; ignored (becomes null) when type="session_ended"
#   type       — "null" (default) for normal messages; "session_ended" for sentinel
#
# Returns: 0 on success, 1 on error.
# ---------------------------------------------------------------------------
append_message() {
    local session_id="$1"
    local sender="$2"
    local content="$3"
    local msg_type="${4:-null}"
    local sessions_base="${TALK_SESSIONS_BASE:-$HOME/.claude/talk-sessions}"

    # Validate required arguments
    if [ -z "$session_id" ]; then
        printf 'append_message: session_id is required\n' >&2
        return 1
    fi
    if [ -z "$sender" ]; then
        printf 'append_message: sender is required\n' >&2
        return 1
    fi

    local messages_log="${sessions_base}/${session_id}/messages.log"
    local lockdir="${messages_log}.lockdir"

    # -------------------------------------------------------------------
    # Build the type/content JSON fragments up front — these do not depend
    # on the current sequence_number, so there is no need to hold the lock
    # while computing them.
    # -------------------------------------------------------------------
    local type_json
    if [ "$msg_type" = "null" ] || [ -z "$msg_type" ]; then
        type_json="null"
    else
        # Encode as a JSON string (e.g. "session_ended")
        type_json="$(printf '%s' "$msg_type" | "$_JQ" -Rs '.' 2>/dev/null)"
        if [ -z "$type_json" ]; then
            printf 'append_message: failed to encode type as JSON string\n' >&2
            return 1
        fi
    fi

    local content_json
    if [ "$msg_type" = "session_ended" ]; then
        # Sentinel row: content is always null per SD §7 data model
        content_json="null"
    else
        # Encode content as a JSON string (handles special chars safely)
        content_json="$(printf '%s' "$content" | "$_JQ" -Rs '.' 2>/dev/null)"
        if [ -z "$content_json" ]; then
            printf 'append_message: failed to encode content as JSON string\n' >&2
            return 1
        fi
    fi

    # -------------------------------------------------------------------
    # Critical section: acquire the lock BEFORE reading the last
    # sequence_number, and hold it through the append — this is the
    # bug-001 fix. Everything that depends on "what is the current last
    # line" must happen atomically with respect to other callers.
    # -------------------------------------------------------------------
    if ! _message_lock_acquire "$lockdir"; then
        return 1
    fi

    # Determine next sequence_number (now inside the lock)
    local last_seq=0
    if [ -f "$messages_log" ] && [ -s "$messages_log" ]; then
        local last_line
        last_line="$(tail -n1 "$messages_log" 2>/dev/null)"
        if [ -n "$last_line" ]; then
            local seq_raw
            seq_raw="$(printf '%s' "$last_line" | "$_JQ" -r '.sequence_number // 0' 2>/dev/null)"
            case "${seq_raw:-0}" in
                ''|*[!0-9]*) last_seq=0 ;;
                *)           last_seq="$seq_raw" ;;
            esac
        fi
    fi
    local next_seq=$((last_seq + 1))

    local timestamp
    timestamp="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

    local json_line
    json_line="$("$_JQ" -cn \
        --arg  session_id      "$session_id"  \
        --arg  sender          "$sender"      \
        --arg  timestamp       "$timestamp"   \
        --argjson content      "$content_json" \
        --argjson sequence_number "$next_seq" \
        --argjson type         "$type_json"   \
        '{
            session_id:      $session_id,
            sender:          $sender,
            timestamp:       $timestamp,
            content:         $content,
            sequence_number: $sequence_number,
            type:            $type
        }' 2>/dev/null)"

    if [ -z "$json_line" ]; then
        printf 'append_message: jq failed to build JSON line for session "%s"\n' \
            "$session_id" >&2
        _message_lock_release "$lockdir"
        return 1
    fi

    printf '%s\n' "$json_line" >> "$messages_log"
    local write_status=$?

    _message_lock_release "$lockdir"
    return $write_status
}
