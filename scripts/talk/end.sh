#!/usr/bin/env sh
# end.sh — Backing script for /talk:end.
#
# Terminates an existing agent-talk session: updates session.json to
# status=ended (atomically, preserving all other fields), appends a sentinel
# row to messages.log, and prints a confirmation to stdout.
#
# If the session is already in status=ended (race condition: the other side
# called /talk:end first), this call is idempotent: prints a friendly message
# and exits 0 without appending another sentinel or modifying session.json.
#
# Usage: end.sh <pair_code>
#
# Arguments:
#   pair_code — session identifier (required, non-empty).
#               Sender role is self-determined from
#               ${_TALK_CALLER_PID:-$(get_stable_agent_id)} compared against
#               session.json.initiator and session.json.peer — no explicit
#               sender argument is required (SD §9.1).
#
# Exit codes:
#   0 — success (session ended) or idempotent (already ended).
#   1 — error; message on stderr.
#
# Error codes (SD §12.2):
#   ERR_TALK_SESSION_NOT_FOUND — pair_code does not exist in TALK_SESSIONS_BASE.
#
# No formal error code is defined for missing arguments or an unrecognized
# caller PID — these are plain stderr messages with exit 1 (SD §12.2 is
# silent on them, matching send.sh's convention).
#
# Testability hook: caller identity is read from
# ${_TALK_CALLER_PID:-$(get_stable_agent_id)}. Setting _TALK_CALLER_PID in
# the environment lets tests simulate different sender roles without needing
# two real separate processes (same pattern as send.sh).
# In production: _TALK_CALLER_PID is unset, so get_stable_agent_id() walks
# up to the long-lived `claude` CLI process for this terminal (stable across
# all Bash tool calls within one Claude Code session).
#
# Race condition / idempotency: both sides may call /talk:end simultaneously.
# Both succeed from the caller's perspective — no error is shown to either.
# The second to reach the status=ended guard (re-read right before the atomic
# write) takes the idempotent path: friendly message, exit 0, no second sentinel.
#
# Honors $TALK_SESSIONS_BASE env var (default: ~/.claude/talk-sessions).
#
# All identifiers, comments, and log messages are in English.
# User-facing output strings are in Vietnamese per SD §9.2 and §12.2.

# ---------------------------------------------------------------------------
# Locate lib directory relative to this script.
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)" || {
    printf 'end.sh: cannot determine script directory\n' >&2
    exit 1
}
LIB_DIR="$SCRIPT_DIR/lib"

# Source required libraries. errors.sh must come first.
. "$LIB_DIR/errors.sh"
. "$LIB_DIR/message.sh"
. "$LIB_DIR/agent_id.sh"

# ---------------------------------------------------------------------------
# Validate argument: <pair_code> is required (usage error, not a domain error).
# SD §12.2 does not define an ERR_TALK_* code for a missing pair_code argument.
# ---------------------------------------------------------------------------
pair_code="$1"
if [ -z "$pair_code" ]; then
    printf 'Cách dùng: end.sh <pair_code>\n' >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Remote mode (FR-016, FR-018, FR-019, change-001): talks-server flips the
# status and appends the sentinel; ending twice is idempotent like local.
# The token record is kept so a later send reports ERR_TALK_SESSION_ENDED
# instead of falling back to a local "not found".
# ---------------------------------------------------------------------------
. "$LIB_DIR/remote.sh"
if talk_remote_has_record "$pair_code"; then
    if ! talk_remote_load_record "$pair_code"; then
        printf 'end.sh: corrupt remote token record for "%s"\n' "$pair_code" >&2
        exit 1
    fi
    if ! talk_remote_call POST "${TR_HOST}/v1/sessions/${pair_code}/end" '{}' "$TR_TOKEN" 20 || \
       [ "$TR_STATUS" != "200" ]; then
        talk_remote_fail "$TR_HOST"
    fi
    already="$(printf '%s' "$TR_BODY" | "$_JQ" -r '.already_ended // false' 2>/dev/null)"
    if [ "$already" = "true" ]; then
        printf 'Phiên chat đã được kết thúc trước đó.\n'
    else
        printf 'Phiên chat %s đã kết thúc.\n' "$pair_code"
    fi
    exit 0
fi

sessions_base="${TALK_SESSIONS_BASE:-$HOME/.claude/talk-sessions}"
session_dir="${sessions_base}/${pair_code}"
session_json="${session_dir}/session.json"

# ---------------------------------------------------------------------------
# Check session directory exists (FR-012 / SD §12.2: ERR_TALK_SESSION_NOT_FOUND).
# Same pattern as connect.sh and send.sh.
# ---------------------------------------------------------------------------
if ! test -d "$session_dir"; then
    talk_fail "$ERR_TALK_SESSION_NOT_FOUND" \
        "Không tìm thấy phiên chat với pair code '${pair_code}'. Kiểm tra lại code hoặc hỏi bên kia."
fi

# ---------------------------------------------------------------------------
# Read current status.
# If already ended → idempotent path: friendly message, exit 0.
# SD §10.2 / D6: "first-write-wins"; the caller who arrives second must NOT
# produce an error — both callers should exit cleanly.
# ---------------------------------------------------------------------------
current_status="$("$_JQ" -r '.status // empty' "$session_json" 2>/dev/null)"

if [ "$current_status" = "ended" ]; then
    printf 'Phiên chat đã được kết thúc trước đó.\n'
    exit 0
fi

# ---------------------------------------------------------------------------
# Read existing fields that must be preserved in the updated session.json.
# atomic_write_session_json() always stamps a fresh created_at — wrong here.
# We follow the same read-existing-fields + jq + mv pattern that connect.sh
# uses for its update so that created_at (and pair_code/initiator/peer) are
# carried forward verbatim.
# ---------------------------------------------------------------------------
existing_pair_code="$("$_JQ" -r '.pair_code        // empty' "$session_json" 2>/dev/null)"
existing_created_at="$("$_JQ" -r '.created_at       // empty' "$session_json" 2>/dev/null)"
existing_initiator="$("$_JQ" -r '.initiator        // empty' "$session_json" 2>/dev/null)"
existing_peer_raw="$("$_JQ" -r '.peer              // empty' "$session_json" 2>/dev/null)"
existing_msg_log_path="$("$_JQ" -r '.message_log_path // empty' "$session_json" 2>/dev/null)"

if [ -z "$existing_pair_code" ] || [ -z "$existing_created_at" ] || \
   [ -z "$existing_initiator" ]; then
    printf 'end.sh: session.json is missing required fields for pair code "%s"\n' \
        "$pair_code" >&2
    exit 1
fi

# Infer message_log_path if absent from session.json.
if [ -z "$existing_msg_log_path" ]; then
    existing_msg_log_path="${session_dir}/messages.log"
fi

# ---------------------------------------------------------------------------
# Determine sender role by comparing caller identity against session fields.
#
# Caller identity: ${_TALK_CALLER_PID:-$(get_stable_agent_id)}
#   - In production: get_stable_agent_id() resolves the long-lived `claude`
#     CLI process for this terminal (stable across all Bash tool calls within
#     one Claude Code session — see agent_id.sh).
#   - In tests: override via _TALK_CALLER_PID env var to simulate either role.
#
# Mirrors send.sh's identical pattern (SD §9.1 / task 5 convention).
# ---------------------------------------------------------------------------
caller_pid="${_TALK_CALLER_PID:-$(get_stable_agent_id)}"

sender=""
if [ "$caller_pid" = "$existing_initiator" ]; then
    sender="initiator"
elif [ -n "$existing_peer_raw" ] && [ "$existing_peer_raw" != "null" ] && \
     [ "$caller_pid" = "$existing_peer_raw" ]; then
    sender="peer"
else
    # Caller is neither initiator nor peer — reject without modifying state.
    # SD §12.2 does not define a formal error code for this case; plain message
    # (same convention as send.sh).
    printf 'end.sh: caller PID %s does not match initiator (%s) or peer (%s) for session "%s"\n' \
        "$caller_pid" "$existing_initiator" "$existing_peer_raw" "$pair_code" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# TOCTOU mitigation: re-read status right before the atomic write.
# If the other side has already ended the session between our first read and
# now, we take the idempotent path rather than appending a duplicate sentinel.
# The remaining window between this re-read and the mv is too small to fully
# close in plain bash without a distributed lock (same accepted tradeoff as
# connect.sh's TOCTOU comment).
# ---------------------------------------------------------------------------
recheck_status="$("$_JQ" -r '.status // empty' "$session_json" 2>/dev/null)"
if [ "$recheck_status" = "ended" ]; then
    printf 'Phiên chat đã được kết thúc trước đó.\n'
    exit 0
fi

# ---------------------------------------------------------------------------
# Build peer JSON value for jq (must be JSON null or a quoted string).
# ---------------------------------------------------------------------------
if [ -z "$existing_peer_raw" ] || [ "$existing_peer_raw" = "null" ]; then
    peer_json="null"
else
    peer_json="\"$existing_peer_raw\""
fi

# ---------------------------------------------------------------------------
# Atomic update: write status=ended, preserving all other fields.
# Follows the same temp-file / rename pattern as connect.sh.
# (Stale temp files are cleaned up by the EXIT trap from errors.sh.)
# ---------------------------------------------------------------------------
tmp_file="${session_dir}/session.json.tmp.$$.${RANDOM}"

if ! "$_JQ" -n \
        --arg  pair_code         "$existing_pair_code"     \
        --arg  created_at        "$existing_created_at"    \
        --arg  status            "ended"                   \
        --arg  initiator         "$existing_initiator"     \
        --argjson peer           "$peer_json"              \
        --arg  message_log_path  "$existing_msg_log_path"  \
        '{
            pair_code:        $pair_code,
            created_at:       $created_at,
            status:           $status,
            initiator:        $initiator,
            peer:             $peer,
            message_log_path: $message_log_path
        }' > "$tmp_file" 2>/dev/null; then
    printf 'end.sh: jq failed to build updated session.json for "%s"\n' "$pair_code" >&2
    rm -f "$tmp_file"
    exit 1
fi

if ! mv -f "$tmp_file" "$session_json" 2>/dev/null; then
    printf 'end.sh: mv failed for session.json update in "%s"\n' "$pair_code" >&2
    rm -f "$tmp_file"
    exit 1
fi

# ---------------------------------------------------------------------------
# Append sentinel row to messages.log (FR-011, SD §9.2 step 3).
# - sender: self-determined above (initiator or peer).
# - content: empty string passed; append_message() sets content=null
#   automatically when type=session_ended (per message.sh contract).
# - type: "session_ended" — the contract watch.sh (task 6) detects to
#   self-terminate and fire attention to the peer agent.
# ---------------------------------------------------------------------------
if ! append_message "$pair_code" "$sender" "" "session_ended"; then
    printf 'end.sh: failed to append sentinel row to session "%s"\n' "$pair_code" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Print confirmation (FR-010 / SD §9.2 output sample).
# ---------------------------------------------------------------------------
printf 'Phiên chat %s đã kết thúc.\n' "$pair_code"

exit 0
