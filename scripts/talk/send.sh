#!/usr/bin/env sh
# send.sh — Backing script for /talk:send "<content>".
#
# Appends a message to an existing agent-talk session's messages.log.
# Determines sender role automatically by comparing the caller's stable
# agent identity (${_TALK_CALLER_PID:-$(get_stable_agent_id)}) against
# session.json.initiator and session.json.peer — no explicit sender
# argument is required (SD §9.1).
#
# Usage: send.sh <pair_code> "<content>"
#
# Arguments:
#   pair_code — session identifier (required, non-empty).
#   content   — message text to send (required, non-empty).
#
# Exit codes:
#   0 — success; message appended, confirmation on stdout.
#   1 — error (see ERR_TALK_* codes or plain usage error); message on stderr.
#
# Error codes used (SD §12.2):
#   ERR_TALK_SESSION_NOT_FOUND — pair_code does not exist in TALK_SESSIONS_BASE.
#   ERR_TALK_SESSION_ENDED     — session status is "ended"; send rejected.
#
# No formal error code is defined for missing arguments or unrecognized caller
# PID — these are plain stderr messages with exit 1 (SD §12.2 is silent on them).
#
# Testability hook: caller identity is read from
# ${_TALK_CALLER_PID:-$(get_stable_agent_id)}. Setting _TALK_CALLER_PID in
# the environment lets tests simulate different sender roles without needing
# two real separate processes.
# In production: _TALK_CALLER_PID is unset, so get_stable_agent_id()
# (agent_id.sh) is used — it walks up to the long-lived `claude` CLI process
# for this terminal, which stays stable across every Bash tool call within
# the same Claude Code session regardless of intermediate shell nesting
# (see new.sh / agent_id.sh comments — a bare $PPID is NOT stable across
# separate invocations since each Bash tool call adds a fresh shell layer).
#
# Honors $TALK_SESSIONS_BASE env var (default: ~/.claude/talk-sessions).
#
# All identifiers, comments, and log messages are in English.
# User-facing output strings are in Vietnamese per SD §9.2 and §12.2.

# ---------------------------------------------------------------------------
# Locate lib directory relative to this script.
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)" || {
    printf 'send.sh: cannot determine script directory\n' >&2
    exit 1
}
LIB_DIR="$SCRIPT_DIR/lib"

# Source required libraries. errors.sh must come first.
. "$LIB_DIR/errors.sh"
. "$LIB_DIR/message.sh"
. "$LIB_DIR/agent_id.sh"

# ---------------------------------------------------------------------------
# Validate arguments: pair_code and content are both required and non-empty.
# SD §12.2 defines no formal ERR_TALK_* code for missing /talk:send arguments
# — emit a plain usage message and exit 1.
# ---------------------------------------------------------------------------
pair_code="$1"
content="$2"

if [ -z "$pair_code" ] || [ -z "$content" ]; then
    printf 'Cách dùng: send.sh <pair_code> "<nội dung>"\n' >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Remote mode (FR-016, FR-018, change-001): this machine holds a role token
# for the code, so talks-server appends the message and assigns the
# sequence_number. The sender role comes from the token, not the PID.
# ---------------------------------------------------------------------------
. "$LIB_DIR/remote.sh"
if talk_remote_has_record "$pair_code"; then
    if ! talk_remote_load_record "$pair_code"; then
        printf 'send.sh: corrupt remote token record for "%s"\n' "$pair_code" >&2
        exit 1
    fi
    if ! talk_remote_call POST "${TR_HOST}/v1/sessions/${pair_code}/messages" \
            "{\"content\": $(talk_json_str "$content")}" "$TR_TOKEN" 20 || \
       [ "$TR_STATUS" != "201" ]; then
        talk_remote_fail "$TR_HOST"
    fi
    sender="$(printf '%s' "$TR_BODY" | "$_JQ" -r '.sender // empty' 2>/dev/null)"
    printf 'Tin nhắn đã được gửi (phiên %s, người gửi: %s).\n' "$pair_code" "${sender:-$TR_ROLE}"
    exit 0
fi

sessions_base="${TALK_SESSIONS_BASE:-$HOME/.claude/talk-sessions}"
session_dir="${sessions_base}/${pair_code}"
session_json="${session_dir}/session.json"

# ---------------------------------------------------------------------------
# Check session directory exists (FR-012 / SD §12.2: ERR_TALK_SESSION_NOT_FOUND).
# Reuses the same pattern as connect.sh.
# ---------------------------------------------------------------------------
if ! test -d "$session_dir"; then
    talk_fail "$ERR_TALK_SESSION_NOT_FOUND" \
        "Không tìm thấy phiên chat với pair code '${pair_code}'. Kiểm tra lại code hoặc hỏi bên kia."
fi

# ---------------------------------------------------------------------------
# Read session status.
# Reject sends to ended sessions (FR-014 / SD §12.2: ERR_TALK_SESSION_ENDED).
# The exact Vietnamese wording matches how connect.sh emits the same code
# (SD §12.2 table row for ERR_TALK_SESSION_ENDED).
# ---------------------------------------------------------------------------
current_status="$("$_JQ" -r '.status // empty' "$session_json" 2>/dev/null)"

if [ "$current_status" = "ended" ]; then
    talk_fail "$ERR_TALK_SESSION_ENDED" \
        "Phiên chat '${pair_code}' đã kết thúc. Không thể gửi tin nhắn vào phiên đã đóng."
fi

# ---------------------------------------------------------------------------
# Determine sender role by comparing caller identity against session fields.
#
# Caller identity: ${_TALK_CALLER_PID:-$(get_stable_agent_id)}
#   - In production: get_stable_agent_id() resolves the long-lived `claude`
#     CLI process for this terminal (stable across all Bash tool calls
#     within one Claude Code session — see agent_id.sh; a bare $PPID is NOT
#     stable across separate invocations).
#   - In tests: override via _TALK_CALLER_PID env var to simulate either role.
#
# SD §9.1 / task 5 spec: only content is passed to /talk:send — the script
# determines sender on its own by reading these fields.
# ---------------------------------------------------------------------------
caller_pid="${_TALK_CALLER_PID:-$(get_stable_agent_id)}"

stored_initiator="$("$_JQ" -r '.initiator // empty' "$session_json" 2>/dev/null)"
stored_peer="$("$_JQ" -r '.peer // empty' "$session_json" 2>/dev/null)"

sender=""
if [ "$caller_pid" = "$stored_initiator" ]; then
    sender="initiator"
elif [ -n "$stored_peer" ] && [ "$stored_peer" != "null" ] && \
     [ "$caller_pid" = "$stored_peer" ]; then
    sender="peer"
else
    # Caller is neither initiator nor peer — reject without appending.
    # SD §12.2 does not define a formal error code for this case; plain message.
    printf 'send.sh: caller PID %s does not match initiator (%s) or peer (%s) for session "%s"\n' \
        "$caller_pid" "$stored_initiator" "$stored_peer" "$pair_code" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Append message to messages.log (FR-007, FR-015).
# - type=null for normal messages (SD §7 data model).
# - sequence_number is computed internally by append_message() — do NOT pass it.
# - content is passed as-is; append_message() encodes it as a JSON string.
# ---------------------------------------------------------------------------
if ! append_message "$pair_code" "$sender" "$content" "null"; then
    printf 'send.sh: failed to append message to session "%s"\n' "$pair_code" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Print success confirmation (FR-007).
# ---------------------------------------------------------------------------
printf 'Tin nhắn đã được gửi (phiên %s, người gửi: %s).\n' "$pair_code" "$sender"

exit 0
