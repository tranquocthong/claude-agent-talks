#!/usr/bin/env sh
# session.sh — Session directory management and atomic metadata writes.
#
# Requires: errors.sh must be sourced before this file.
# Requires: jq (resolved from PATH, override with $_JQ) and date (POSIX-compatible).
#
# Provides:
#   create_session_dir <pair_code>
#       Create ~/.claude/talk-sessions/<pair_code>/ (and the base dir) via
#       `mkdir -p`. Verifies writability. Prints the session dir path to stdout.
#       Returns 0 on success, 1 on failure (with message to stderr).
#       Honors $TALK_SESSIONS_BASE env var (default: ~/.claude/talk-sessions).
#
#   atomic_write_session_json <pair_code> <status> <initiator> <peer> <msg_log_path>
#       Write session.json atomically: build JSON with jq, write to a temp file
#       (session.json.tmp.<PID>.<RANDOM>), then rename over the final path.
#       Also removes stale *.tmp.* files older than 60 minutes from the session dir.
#       Pass "null" (the literal string) for <peer> when the peer is not yet set.
#       Returns 0 on success, 1 on failure.
#
# All identifiers, comments, and messages are in English (project convention).

# Guard against double-sourcing
if [ -n "${_SESSION_SH_LOADED:-}" ]; then
    return 0
fi
_SESSION_SH_LOADED=1

# ---------------------------------------------------------------------------
# Configuration (override via environment for testing)
# ---------------------------------------------------------------------------
# TALK_SESSIONS_BASE is read at call time (not cached at source time) so that
# test scripts can set it after sourcing.

_JQ="${_JQ:-$(command -v jq 2>/dev/null || printf /usr/bin/jq)}"

# ---------------------------------------------------------------------------
# create_session_dir: initialize base and per-session directories.
#
# Usage: create_session_dir <pair_code>
# Output: prints the session directory path to stdout on success.
# Returns: 0 on success, 1 on error.
# ---------------------------------------------------------------------------
create_session_dir() {
    local pair_code="$1"
    local sessions_base="${TALK_SESSIONS_BASE:-$HOME/.claude/talk-sessions}"

    # Validate argument
    if [ -z "$pair_code" ]; then
        printf 'create_session_dir: pair_code argument is required\n' >&2
        return 1
    fi

    local session_dir="${sessions_base}/${pair_code}"

    # Create the full directory tree (base + session subdir)
    if ! mkdir -p "$session_dir" 2>/dev/null; then
        printf 'create_session_dir: failed to create "%s" (permission denied or disk full)\n' \
            "$session_dir" >&2
        return 1
    fi

    # Verify the session dir is writable
    if ! test -w "$session_dir"; then
        printf 'create_session_dir: directory "%s" is not writable\n' "$session_dir" >&2
        return 1
    fi

    # Print the path so callers can capture it
    printf '%s\n' "$session_dir"
    return 0
}

# ---------------------------------------------------------------------------
# atomic_write_session_json: write session.json via temp-file + atomic rename.
#
# Usage:
#   atomic_write_session_json <pair_code> <status> <initiator> <peer> <message_log_path>
#
# Arguments:
#   pair_code        — session identifier
#   status           — "waiting" | "connected" | "ended"
#   initiator        — agent identifier string
#   peer             — agent identifier string, or "null" for JSON null
#   message_log_path — absolute path to messages.log (inferred if empty)
#
# Returns: 0 on success, 1 on error.
# ---------------------------------------------------------------------------
atomic_write_session_json() {
    local pair_code="$1"
    local status="$2"
    local initiator="$3"
    local peer="$4"
    local message_log_path="$5"
    local sessions_base="${TALK_SESSIONS_BASE:-$HOME/.claude/talk-sessions}"

    # Validate required arguments
    if [ -z "$pair_code" ]; then
        printf 'atomic_write_session_json: pair_code is required\n' >&2
        return 1
    fi
    if [ -z "$status" ]; then
        printf 'atomic_write_session_json: status is required\n' >&2
        return 1
    fi
    if [ -z "$initiator" ]; then
        printf 'atomic_write_session_json: initiator is required\n' >&2
        return 1
    fi

    local session_dir="${sessions_base}/${pair_code}"
    local session_json="${session_dir}/session.json"
    local tmp_file="${session_dir}/session.json.tmp.$$.${RANDOM}"

    # Infer message_log_path if not provided
    if [ -z "$message_log_path" ]; then
        message_log_path="${session_dir}/messages.log"
    fi

    # Remove stale temp files in the session dir (> 60 minutes old) before writing
    find "$session_dir" -name "session.json.tmp.*" -mmin +60 -delete 2>/dev/null || true

    # Build the JSON value for peer: JSON null or a quoted string
    local peer_json
    if [ -z "$peer" ] || [ "$peer" = "null" ]; then
        peer_json="null"
    else
        # Use jq to safely encode the peer identifier as a JSON string
        peer_json="$(printf '%s' "$peer" | "$_JQ" -Rs '.' 2>/dev/null)"
        if [ -z "$peer_json" ]; then
            printf 'atomic_write_session_json: failed to encode peer as JSON string\n' >&2
            return 1
        fi
    fi

    # Capture current time in ISO8601 UTC
    local created_at
    created_at="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

    # Build JSON and write to temp file
    if ! "$_JQ" -n \
        --arg  pair_code         "$pair_code"         \
        --arg  created_at        "$created_at"        \
        --arg  status            "$status"            \
        --arg  initiator         "$initiator"         \
        --argjson peer           "$peer_json"         \
        --arg  message_log_path  "$message_log_path"  \
        '{
            pair_code:        $pair_code,
            created_at:       $created_at,
            status:           $status,
            initiator:        $initiator,
            peer:             $peer,
            message_log_path: $message_log_path
        }' > "$tmp_file" 2>/dev/null; then
        printf 'atomic_write_session_json: jq failed to build JSON for "%s"\n' \
            "$pair_code" >&2
        rm -f "$tmp_file"
        return 1
    fi

    # Atomic rename: mv -f overwrites atomically on POSIX filesystems
    if ! mv -f "$tmp_file" "$session_json" 2>/dev/null; then
        printf 'atomic_write_session_json: mv failed for "%s"\n' "$session_json" >&2
        rm -f "$tmp_file"
        return 1
    fi

    return 0
}
