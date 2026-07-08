#!/usr/bin/env sh
# message.sh — NDJSON message appending for agent-talk sessions.
#
# Requires: errors.sh must be sourced before this file.
# Requires: jq (/usr/bin/jq), tail, date (POSIX-compatible).
#
# Provides:
#   append_message <session_id> <sender> <content> [<type>]
#       Append one NDJSON line to messages.log for the given session.
#       Determines the next sequence_number by reading the last line of the log.
#       Empty log file → sequence_number starts at 1.
#       Uses flock if available (Linux); falls back to POSIX atomic append
#       (safe for single-line writes under PIPE_BUF, ~4096 bytes) on macOS.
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

_JQ="${_JQ:-/usr/bin/jq}"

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

    # ---------------------------------------------------------------------------
    # Determine next sequence_number
    # ---------------------------------------------------------------------------
    local last_seq=0
    if [ -f "$messages_log" ] && [ -s "$messages_log" ]; then
        # Read the last line; extract sequence_number via jq
        local last_line
        last_line="$(tail -n1 "$messages_log" 2>/dev/null)"
        if [ -n "$last_line" ]; then
            local seq_raw
            seq_raw="$(printf '%s' "$last_line" | "$_JQ" -r '.sequence_number // 0' 2>/dev/null)"
            # Validate it's a non-negative integer
            case "${seq_raw:-0}" in
                ''|*[!0-9]*) last_seq=0 ;;
                *)           last_seq="$seq_raw" ;;
            esac
        fi
    fi
    local next_seq=$((last_seq + 1))

    # ---------------------------------------------------------------------------
    # Build JSON values for type and content
    # ---------------------------------------------------------------------------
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

    # ---------------------------------------------------------------------------
    # Capture timestamp
    # ---------------------------------------------------------------------------
    local timestamp
    timestamp="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

    # ---------------------------------------------------------------------------
    # Build compact NDJSON line
    # ---------------------------------------------------------------------------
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
        return 1
    fi

    # ---------------------------------------------------------------------------
    # Append to messages.log
    #
    # Locking strategy:
    #   - If flock is available (Linux), use exclusive file lock.
    #   - Otherwise (macOS — flock not installed), rely on POSIX atomic append:
    #     write(2) with O_APPEND is atomic for writes <= PIPE_BUF (~4096 bytes)
    #     on the same local filesystem. A single compact NDJSON line is well
    #     under 4096 bytes for typical chat messages, making this safe.
    # ---------------------------------------------------------------------------
    if command -v flock > /dev/null 2>&1; then
        # flock available — use exclusive lock on a lock file
        (
            flock -x 200
            printf '%s\n' "$json_line" >> "$messages_log"
        ) 200>"${messages_log}.lock"
        return $?
    else
        # flock not available (this machine is macOS — confirmed absent)
        # POSIX atomic append: safe for single-line writes under PIPE_BUF
        printf '%s\n' "$json_line" >> "$messages_log"
        return $?
    fi
}
