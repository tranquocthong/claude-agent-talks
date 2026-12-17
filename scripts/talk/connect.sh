#!/usr/bin/env sh
# connect.sh — Backing script for /talk:connect <pair_code>.
#
# Joins an existing agent-talk session: verifies the pair code, transitions
# session.json from status=waiting to status=connected (registering this agent
# as peer), reads the opening message (seq=1), and prints it to stdout.
#
# Usage:  connect.sh <pair_code>
#
# Arguments:
#   pair_code — identifier of the session to join (required).
#
# Exit codes:
#   0 — success; connected, opening message printed.
#   1 — error (see ERR_TALK_* codes below); message on stderr.
#
# Error codes (SD §12.2):
#   ERR_TALK_SESSION_NOT_FOUND — pair_code directory does not exist.
#   ERR_TALK_SESSION_FULL      — session is already in status=connected.
#   ERR_TALK_SESSION_ENDED     — session is in status=ended.
#
# TOCTOU note: there is a small race window between reading status=waiting and
# writing status=connected. A concurrent connect.sh could read waiting and both
# proceed; only one will win the atomic mv rename, but both may read the same
# waiting status initially. We mitigate this by re-reading status just before
# the write; the remaining window is accepted as a known limitation in plain
# bash without a distributed lock. (A future improvement could use a lock file
# with a busy-loop, but that adds complexity not warranted by the scope.)
#
# Watcher hook: after connect succeeds, the Background Watcher (SD §10.8,
# FR-008) will be launched here in task 6 to monitor messages.log for new
# messages and fire attention. The comment below marks the intended hook point.
#
# Honors $TALK_SESSIONS_BASE env var (default: ~/.claude/talk-sessions).
#
# All identifiers, comments, and log messages are in English.
# User-facing output strings are in Vietnamese per SD §9.2 and §12.2.

# ---------------------------------------------------------------------------
# Locate lib directory relative to this script.
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)" || {
    printf 'connect.sh: cannot determine script directory\n' >&2
    exit 1
}
LIB_DIR="$SCRIPT_DIR/lib"

# Source required libraries in dependency order.
# errors.sh must come first — the other libs depend on it.
. "$LIB_DIR/errors.sh"
. "$LIB_DIR/session.sh"
. "$LIB_DIR/message.sh"
. "$LIB_DIR/agent_id.sh"

# ---------------------------------------------------------------------------
# Validate argument: <pair_code> is required (usage error, not a domain error).
# SD §12.2 does not define an ERR_TALK_* code for a missing pair_code argument,
# so we emit a plain usage message and exit 1 without an error code constant.
# ---------------------------------------------------------------------------
pair_code="$1"
if [ -z "$pair_code" ]; then
    printf 'Cách dùng: connect.sh <pair_code>\n' >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Remote mode (FR-016, FR-018, FR-019, change-001): a 16-char code is a
# talks-server session. The server performs the waiting -> connected
# transition atomically and returns the peer's role token + opening message.
# A 6-char code always takes the local path below.
# ---------------------------------------------------------------------------
. "$LIB_DIR/remote.sh"
if talk_is_remote_code "$pair_code"; then
    host="$(talk_remote_host)"
    if [ -z "$host" ]; then
        talk_fail "$ERR_TALK_REMOTE_UNAVAILABLE" \
            "Pair code '${pair_code}' là phiên remote nhưng máy này chưa cấu hình TALK_HOST_URL (env hoặc ~/.claude/talk.conf)."
    fi
    if ! talk_remote_call POST "${host}/v1/sessions/${pair_code}/connect" '{}' "" 20 || \
       [ "$TR_STATUS" != "200" ]; then
        talk_remote_fail "$host"
    fi
    token="$(printf '%s' "$TR_BODY" | "$_JQ" -r '.token // empty' 2>/dev/null)"
    opening_content="$(printf '%s' "$TR_BODY" | "$_JQ" -r '.opening // empty' 2>/dev/null)"
    if [ -z "$token" ]; then
        TR_STATUS="invalid"
        talk_remote_fail "$host"
    fi
    if ! talk_remote_save_record "$pair_code" "$host" "peer" "$token"; then
        printf 'connect.sh: failed to save remote token record for "%s"\n' "$pair_code" >&2
        exit 1
    fi
    printf 'Đã kết nối phiên %s. Tin nhắn mở đầu: "%s"\n' "$pair_code" "$opening_content"
    exit 0
fi

sessions_base="${TALK_SESSIONS_BASE:-$HOME/.claude/talk-sessions}"
session_dir="${sessions_base}/${pair_code}"
session_json="${session_dir}/session.json"

# ---------------------------------------------------------------------------
# Check that the session directory exists (FR-012).
# Per SD §12.2: ERR_TALK_SESSION_NOT_FOUND.
# ---------------------------------------------------------------------------
if ! test -d "$session_dir"; then
    talk_fail "$ERR_TALK_SESSION_NOT_FOUND" \
        "Không tìm thấy phiên chat với pair code '${pair_code}'. Kiểm tra lại code hoặc hỏi bên kia."
fi

# ---------------------------------------------------------------------------
# Read current session status and enforce state guards (FR-005, FR-012, FR-013).
# ---------------------------------------------------------------------------
current_status="$("$_JQ" -r '.status // empty' "$session_json" 2>/dev/null)"

case "$current_status" in
    connected)
        # FR-013: session already has two participants — reject third party.
        # SD §12.2: ERR_TALK_SESSION_FULL.
        talk_fail "$ERR_TALK_SESSION_FULL" \
            "Phiên chat '${pair_code}' đã có đủ 2 bên tham gia, không thể ghép thêm."
        ;;
    ended)
        # SD §12.2: ERR_TALK_SESSION_ENDED.
        talk_fail "$ERR_TALK_SESSION_ENDED" \
            "Phiên chat '${pair_code}' đã kết thúc. Không thể gửi tin nhắn vào phiên đã đóng."
        ;;
    waiting)
        # Proceed to connect.
        ;;
    *)
        printf 'connect.sh: unexpected session status "%s" for pair code "%s"\n' \
            "$current_status" "$pair_code" >&2
        exit 1
        ;;
esac

# ---------------------------------------------------------------------------
# Read existing fields that must be preserved in the updated session.json.
# atomic_write_session_json does not accept created_at as a parameter — it
# always generates a fresh timestamp. To satisfy TC-002 (created_at unchanged),
# we perform the update directly with jq + atomic mv, following the same
# temp-file / rename pattern that atomic_write_session_json uses.
# ---------------------------------------------------------------------------
existing_initiator="$("$_JQ" -r '.initiator // empty' "$session_json" 2>/dev/null)"
existing_created_at="$("$_JQ" -r '.created_at // empty' "$session_json" 2>/dev/null)"
existing_msg_log_path="$("$_JQ" -r '.message_log_path // empty' "$session_json" 2>/dev/null)"

if [ -z "$existing_initiator" ] || [ -z "$existing_created_at" ]; then
    printf 'connect.sh: session.json is missing required fields for pair code "%s"\n' \
        "$pair_code" >&2
    exit 1
fi

# Infer message_log_path if the stored value is absent.
if [ -z "$existing_msg_log_path" ]; then
    existing_msg_log_path="${session_dir}/messages.log"
fi

# ---------------------------------------------------------------------------
# TOCTOU mitigation: re-read status immediately before the atomic write.
# If another connect.sh has already won the race, we catch it here and emit
# the appropriate error — the window between this re-read and the mv is too
# small to fully close in plain bash, but this greatly reduces the risk.
# ---------------------------------------------------------------------------
recheck_status="$("$_JQ" -r '.status // empty' "$session_json" 2>/dev/null)"
if [ "$recheck_status" != "waiting" ]; then
    case "$recheck_status" in
        connected)
            talk_fail "$ERR_TALK_SESSION_FULL" \
                "Phiên chat '${pair_code}' đã có đủ 2 bên tham gia, không thể ghép thêm."
            ;;
        ended)
            talk_fail "$ERR_TALK_SESSION_ENDED" \
                "Phiên chat '${pair_code}' đã kết thúc. Không thể gửi tin nhắn vào phiên đã đóng."
            ;;
        *)
            printf 'connect.sh: session status changed to "%s" before write\n' \
                "$recheck_status" >&2
            exit 1
            ;;
    esac
fi

# Use get_stable_agent_id() (agent_id.sh), NOT $$ or a bare $PPID — mirrors
# the fix in new.sh. It walks up to the long-lived `claude` CLI process for
# this session/terminal, which stays stable across every future Bash tool
# call within it, so send.sh can compare its own stable id against
# session.json's initiator/peer fields to self-identify its sender role.
peer="$(get_stable_agent_id)"

# ---------------------------------------------------------------------------
# Atomic update: write status=connected, peer=<peer_id> while preserving all
# other fields. Build JSON with jq, write to a temp file, then rename over the
# final path — the same atomic pattern used by atomic_write_session_json.
# (Stale temp files are cleaned up by the EXIT trap from errors.sh.)
# ---------------------------------------------------------------------------
tmp_file="${session_dir}/session.json.tmp.$$.${RANDOM}"

if ! "$_JQ" -n \
        --arg pair_code         "$pair_code"              \
        --arg created_at        "$existing_created_at"    \
        --arg status            "connected"               \
        --arg initiator         "$existing_initiator"     \
        --arg peer              "$peer"                   \
        --arg message_log_path  "$existing_msg_log_path"  \
        '{
            pair_code:        $pair_code,
            created_at:       $created_at,
            status:           $status,
            initiator:        $initiator,
            peer:             $peer,
            message_log_path: $message_log_path
        }' > "$tmp_file" 2>/dev/null; then
    printf 'connect.sh: jq failed to build updated session.json for "%s"\n' "$pair_code" >&2
    rm -f "$tmp_file"
    exit 1
fi

if ! mv -f "$tmp_file" "$session_json" 2>/dev/null; then
    printf 'connect.sh: mv failed for session.json update in "%s"\n' "$pair_code" >&2
    rm -f "$tmp_file"
    exit 1
fi

# ---------------------------------------------------------------------------
# Read the opening message (seq=1) from messages.log (FR-006).
# Per SD §9.2 step 3: read the first line of messages.log and extract .content.
# ---------------------------------------------------------------------------
messages_log="${session_dir}/messages.log"

if [ ! -f "$messages_log" ]; then
    printf 'connect.sh: messages.log not found for pair code "%s"\n' "$pair_code" >&2
    exit 1
fi

opening_msg_line="$(head -n1 "$messages_log" 2>/dev/null)"
if [ -z "$opening_msg_line" ]; then
    printf 'connect.sh: messages.log is empty for pair code "%s"\n' "$pair_code" >&2
    exit 1
fi

opening_content="$(printf '%s' "$opening_msg_line" | \
    "$_JQ" -r '.content // empty' 2>/dev/null)"

# ---------------------------------------------------------------------------
# Output: connection confirmation + opening message (FR-006).
# Output sample from SD §9.2 (Vietnamese user-facing string).
# ---------------------------------------------------------------------------
printf 'Đã kết nối phiên %s. Tin nhắn mở đầu: "%s"\n' "$pair_code" "$opening_content"

# Background Watcher (SD §10.8, FR-008) integration note:
# The watcher is launched by the invoking agent (not by this script) using the
# Monitor tool immediately after this script exits 0.  See the instructions in
# .claude/commands/talk/connect.md (Step 4) for the exact Monitor call.
# Command: scripts/talk/watch.sh <pair_code> 1
#   start_seq=1 because the peer just received seq=1 synchronously above and
#   should only be notified of seq > 1 (the initiator's replies).

exit 0
