#!/usr/bin/env sh
# Tests for scripts/talk/lib/message.sh
#
# Covers:
#   - append_message: NDJSON line with all required fields
#   - sequence_number starts at 1 for empty/new file
#   - sequence_number increments correctly on each call
#   - type=null for normal messages
#   - type="session_ended" for sentinel row; content=null
#   - creates messages.log if it doesn't exist
#   - argument validation (empty session_id / sender rejected)
#
# NOTE: do NOT use set -e — tests must observe failure, not abort on it.

TESTS_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)" || {
    echo "FATAL: cannot determine tests dir" >&2; exit 1
}
LIB_DIR="$(cd "$TESTS_DIR/../lib" 2>/dev/null && pwd)" || {
    echo "FATAL: lib dir not found at $TESTS_DIR/../lib" >&2; exit 1
}

# Load test helpers
. "$TESTS_DIR/helpers.sh"

# Use a temp dir as sessions base
TEST_BASE_DIR="${TMPDIR:-/tmp}/talk-test-message-$$"
mkdir -p "$TEST_BASE_DIR"
export TALK_SESSIONS_BASE="$TEST_BASE_DIR"
export TALK_LIB_DIR="$LIB_DIR"

# Source libs only if they exist.
# bash 3.2 (macOS /bin/sh) exits the entire shell on `. nonexistent_file`,
# so we must guard with a file-existence check.
[ -f "$LIB_DIR/errors.sh" ] && . "$LIB_DIR/errors.sh"
[ -f "$LIB_DIR/message.sh" ] && . "$LIB_DIR/message.sh"

# Set our own cleanup trap AFTER sourcing libs so it wins over any trap errors.sh registers.
cleanup() {
    rm -rf "$TEST_BASE_DIR"
}
trap cleanup EXIT INT TERM

printf '# test_message.sh — NDJSON message append\n'
printf '# LIB_DIR: %s\n' "$LIB_DIR"
printf '# TALK_SESSIONS_BASE: %s\n' "$TEST_BASE_DIR"
printf '\n'

# ---------------------------------------------------------------------------
# Setup: create a session directory (without needing session.sh)
# ---------------------------------------------------------------------------
SESSION_ID="msg-test-$(date +%s)-$$"
SESSION_DIR="$TEST_BASE_DIR/$SESSION_ID"
mkdir -p "$SESSION_DIR"
MESSAGES_LOG="$SESSION_DIR/messages.log"

# ---------------------------------------------------------------------------
# Group: first message (seq=1, file created on demand)
# ---------------------------------------------------------------------------
printf '# --- first message append ---\n'

first_exit=0
append_message "$SESSION_ID" "initiator" "Hello from initiator" "null" || first_exit=$?
assert_success "$first_exit" "append_message returns 0 on first call"
assert_file_exists "$MESSAGES_LOG" "messages.log created by first append"

line1="$(head -n1 "$MESSAGES_LOG" 2>/dev/null)"
assert_json_field "$line1" '.session_id'       "$SESSION_ID"          "line1 session_id correct"
assert_json_field "$line1" '.sender'           "initiator"            "line1 sender=initiator"
assert_json_field "$line1" '.sequence_number'  "1"                    "line1 sequence_number=1"
assert_json_field "$line1" '.content'          "Hello from initiator" "line1 content matches"
assert_json_field "$line1" '.type'             "null"                 "line1 type=null for normal message"
ts1="$(printf '%s' "$line1" | /usr/bin/jq -r '.timestamp' 2>/dev/null)" || true
assert_contains "$ts1" "T" "line1 timestamp is ISO8601 (contains T)"

# ---------------------------------------------------------------------------
# Group: second message (seq=2)
# ---------------------------------------------------------------------------
printf '\n# --- second message append ---\n'

second_exit=0
append_message "$SESSION_ID" "peer" "Reply from peer" "null" || second_exit=$?
assert_success "$second_exit" "append_message returns 0 on second call"

line_count="$(wc -l < "$MESSAGES_LOG" 2>/dev/null | tr -d ' ')"
assert_eq "$line_count" "2" "messages.log has 2 lines after 2 appends"

line2="$(tail -n1 "$MESSAGES_LOG" 2>/dev/null)"
assert_json_field "$line2" '.sequence_number' "2"               "line2 sequence_number=2"
assert_json_field "$line2" '.sender'          "peer"            "line2 sender=peer"
assert_json_field "$line2" '.content'         "Reply from peer" "line2 content correct"

# ---------------------------------------------------------------------------
# Group: third message (seq=3)
# ---------------------------------------------------------------------------
printf '\n# --- third message append ---\n'

third_exit=0
append_message "$SESSION_ID" "initiator" "Thanks" "null" || third_exit=$?
assert_success "$third_exit" "append_message returns 0 on third call"

line3="$(tail -n1 "$MESSAGES_LOG" 2>/dev/null)"
assert_json_field "$line3" '.sequence_number' "3" "line3 sequence_number=3"

# ---------------------------------------------------------------------------
# Group: sentinel row (type="session_ended", content=null, seq=4)
# ---------------------------------------------------------------------------
printf '\n# --- sentinel message ---\n'

sentinel_exit=0
append_message "$SESSION_ID" "initiator" "" "session_ended" || sentinel_exit=$?
assert_success "$sentinel_exit" "append_message returns 0 for sentinel row"

sentinel_line="$(tail -n1 "$MESSAGES_LOG" 2>/dev/null)"
assert_json_field "$sentinel_line" '.type'             "session_ended" "sentinel type=session_ended"
assert_json_field "$sentinel_line" '.content'          "null"          "sentinel content=null"
assert_json_field "$sentinel_line" '.sequence_number'  "4"             "sentinel sequence_number=4"
assert_json_field "$sentinel_line" '.sender'           "initiator"     "sentinel sender=initiator"

# ---------------------------------------------------------------------------
# Group: all lines are valid JSON
# ---------------------------------------------------------------------------
printf '\n# --- all lines valid JSON ---\n'

total_lines="$(wc -l < "$MESSAGES_LOG" | tr -d ' ')"
valid_lines="$(< "$MESSAGES_LOG" /usr/bin/jq -c '.' 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "$valid_lines" "$total_lines" "all $total_lines lines parse as valid JSON"

# ---------------------------------------------------------------------------
# Group: fresh session starts at seq=1
# ---------------------------------------------------------------------------
printf '\n# --- fresh session starts at seq=1 ---\n'

SESSION_ID2="msg-fresh-$(date +%s)-$$"
mkdir -p "$TEST_BASE_DIR/$SESSION_ID2"

fresh_exit=0
append_message "$SESSION_ID2" "initiator" "First question" "null" || fresh_exit=$?
assert_success "$fresh_exit" "fresh session append succeeds"

fresh_line="$(head -n1 "$TEST_BASE_DIR/$SESSION_ID2/messages.log" 2>/dev/null)"
assert_json_field "$fresh_line" '.sequence_number' "1" "fresh session first message seq=1"

# ---------------------------------------------------------------------------
# Group: argument validation
# ---------------------------------------------------------------------------
printf '\n# --- argument validation ---\n'

bad_exit=0
append_message "" "initiator" "content" "null" > /dev/null 2>&1 || bad_exit=$?
assert_fail "$bad_exit" "append_message fails on empty session_id"

bad_exit2=0
append_message "$SESSION_ID" "" "content" "null" > /dev/null 2>&1 || bad_exit2=$?
assert_fail "$bad_exit2" "append_message fails on empty sender"

# ---------------------------------------------------------------------------
finish_tests
