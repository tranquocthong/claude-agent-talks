#!/usr/bin/env sh
# new.sh — Backing script for /talk:new <question>.
#
# Creates a new agent-talk session: generates a unique pair code, initialises
# the session directory and session.json (status=waiting), writes the opening
# message as the first entry in messages.log (seq=1, sender=initiator), and
# prints the pair code to stdout.
#
# Usage:  new.sh <question>
#
# Arguments:
#   question — non-empty opening message/question (required).
#
# Exit codes:
#   0 — success; pair code printed to stdout.
#   1 — error (missing/empty question, or internal failure); message on stderr.
#
# Honors $TALK_SESSIONS_BASE (default: ~/.claude/talk-sessions).
#
# All identifiers, comments, and log messages are in English.
# User-facing output strings are in Vietnamese per SD §9.2 and §12.2.

# ---------------------------------------------------------------------------
# Locate lib directory relative to this script.
# Using $0 works whether the script is called as sh /abs/path/new.sh or via
# a symlink — dirname gives the directory that contains this file.
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)" || {
    printf 'new.sh: cannot determine script directory\n' >&2
    exit 1
}
LIB_DIR="$SCRIPT_DIR/lib"

# Source required libraries in dependency order.
# errors.sh must come first — the other libs depend on it.
. "$LIB_DIR/errors.sh"
. "$LIB_DIR/pair_code.sh"
. "$LIB_DIR/session.sh"
. "$LIB_DIR/message.sh"
. "$LIB_DIR/agent_id.sh"

# ---------------------------------------------------------------------------
# Validate argument: <question> must be present and non-empty (FR-001).
# Per SD §12.2: emit ERR_TALK_MISSING_QUESTION and exit 1, creating nothing.
# ---------------------------------------------------------------------------
question="$1"
if [ -z "$question" ]; then
    talk_fail "$ERR_TALK_MISSING_QUESTION" \
        "Cần cung cấp câu hỏi hoặc nội dung mở đầu. Ví dụ: /talk:new Hãy review hàm X cho tôi."
fi

# ---------------------------------------------------------------------------
# Remote mode (FR-016, FR-017, FR-018, change-001): when TALK_HOST_URL is
# configured, talks-server creates the session and issues a 16-char pair code
# plus the initiator's role token. The token is stored locally (mode 600) so
# later send/end/watch calls on this machine authenticate as the initiator.
# ---------------------------------------------------------------------------
. "$LIB_DIR/remote.sh"
if talk_remote_wanted_for_new; then
    host="$(talk_remote_host)"
    if ! talk_remote_call POST "${host}/v1/sessions" \
            "{\"question\": $(talk_json_str "$question")}" "" 20 || \
       [ "$TR_STATUS" != "201" ]; then
        talk_remote_fail "$host"
    fi
    pair_code="$(printf '%s' "$TR_BODY" | "$_JQ" -r '.pair_code // empty' 2>/dev/null)"
    token="$(printf '%s' "$TR_BODY" | "$_JQ" -r '.token // empty' 2>/dev/null)"
    if ! talk_is_remote_code "$pair_code" || [ -z "$token" ]; then
        TR_STATUS="invalid"
        talk_remote_fail "$host"
    fi
    if ! talk_remote_save_record "$pair_code" "$host" "initiator" "$token"; then
        printf 'new.sh: failed to save remote token record for "%s"\n' "$pair_code" >&2
        exit 1
    fi
    printf 'Phiên chat đã tạo. Pair code: %s. Chia sẻ code này cho agent kia để ghép vào.\n' \
        "$pair_code"
    exit 0
fi

# ---------------------------------------------------------------------------
# Generate a unique pair code (FR-002).
# generate_pair_code scans TALK_SESSIONS_BASE for collisions and retries up
# to 10 times; fails with a message to stderr on exhaustion.
# ---------------------------------------------------------------------------
pair_code="$(generate_pair_code)" || {
    printf 'new.sh: failed to generate a unique pair code\n' >&2
    exit 1
}

# ---------------------------------------------------------------------------
# Create session directory (FR-002).
# create_session_dir prints the absolute path to stdout on success.
# ---------------------------------------------------------------------------
session_dir="$(create_session_dir "$pair_code")" || {
    printf 'new.sh: failed to create session directory for pair code "%s"\n' \
        "$pair_code" >&2
    exit 1
}

# Derive the message log path so it can be stored in session.json.
message_log_path="${session_dir}/messages.log"

# Use get_stable_agent_id() (agent_id.sh) as the initiator identifier, NOT
# $$ or a bare $PPID — both are unique per invocation/per intermediate shell
# layer and would change on every future /talk:send call from the same
# Claude Code session, making them useless for later self-identification
# (send.sh needs to compare "am I the initiator or the peer?" across
# separate script invocations). get_stable_agent_id() walks up to the
# long-lived `claude` CLI process for this session/terminal, which stays
# stable across every Bash tool call made within it regardless of nesting.
# Any non-empty opaque string is a valid agent identifier per session.sh's
# contract.
initiator="$(get_stable_agent_id)"

# ---------------------------------------------------------------------------
# Atomic write session.json with status=waiting (FR-002).
# SD §9.2 step ordering: session.json must be written BEFORE the opening
# message is appended. On failure, remove the session directory to avoid
# leaving a half-initialised session behind.
# ---------------------------------------------------------------------------
if ! atomic_write_session_json \
        "$pair_code" "waiting" "$initiator" "null" "$message_log_path"; then
    printf 'new.sh: failed to write session.json for pair code "%s"\n' \
        "$pair_code" >&2
    rm -rf "$session_dir"
    exit 1
fi

# ---------------------------------------------------------------------------
# Append the opening message as sequence_number=1 (FR-003).
# sender=initiator, type=null (normal message per SD §7 data model).
# On failure, roll back the session directory.
# ---------------------------------------------------------------------------
if ! append_message "$pair_code" "initiator" "$question" "null"; then
    printf 'new.sh: failed to write opening message for pair code "%s"\n' \
        "$pair_code" >&2
    rm -rf "$session_dir"
    exit 1
fi

# ---------------------------------------------------------------------------
# Display pair code in output (FR-004).
# Output sample from SD §9.2 (Vietnamese user-facing string).
# ---------------------------------------------------------------------------
printf 'Phiên chat đã tạo. Pair code: %s. Chia sẻ code này cho agent kia để ghép vào.\n' \
    "$pair_code"

exit 0
