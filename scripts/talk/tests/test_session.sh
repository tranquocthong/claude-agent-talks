#!/usr/bin/env sh
# Tests for scripts/talk/lib/session.sh and scripts/talk/lib/errors.sh
#
# Covers:
#   - create_session_dir: directory creation + writability
#   - atomic_write_session_json: JSON fields, atomicity, stale-tmp cleanup
#   - talk_fail: writes to stderr, exits non-zero
#   - retry_on_failure: retries up to 3 times with backoff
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

# Use a temp dir as sessions base to avoid polluting ~/.claude/
TEST_BASE_DIR="${TMPDIR:-/tmp}/talk-test-session-$$"
mkdir -p "$TEST_BASE_DIR"
export TALK_SESSIONS_BASE="$TEST_BASE_DIR"
export TALK_LIB_DIR="$LIB_DIR"

# Source the lib files under test only if they exist.
# bash 3.2 (macOS /bin/sh) exits the entire shell on `. nonexistent_file`,
# so we must guard with a file-existence check.
[ -f "$LIB_DIR/errors.sh" ] && . "$LIB_DIR/errors.sh"
[ -f "$LIB_DIR/session.sh" ] && . "$LIB_DIR/session.sh"

# Set our own cleanup trap AFTER sourcing libs so it wins over any trap errors.sh registers.
cleanup() {
    rm -rf "$TEST_BASE_DIR"
}
trap cleanup EXIT INT TERM

printf '# test_session.sh — session storage + error handling\n'
printf '# LIB_DIR: %s\n' "$LIB_DIR"
printf '# TALK_SESSIONS_BASE: %s\n' "$TEST_BASE_DIR"
printf '\n'

# ---------------------------------------------------------------------------
# Group: create_session_dir
# ---------------------------------------------------------------------------
printf '# --- create_session_dir ---\n'

PAIR1="tc-dir-$(date +%s)-$$"
result_dir=""
create_exit=0
result_dir="$(create_session_dir "$PAIR1" 2>/dev/null)" || create_exit=$?
assert_success "$create_exit" "create_session_dir returns 0"
assert_dir_exists "$TEST_BASE_DIR/$PAIR1" "session directory created under TALK_SESSIONS_BASE"
assert_dir_writable "$TEST_BASE_DIR/$PAIR1" "session directory is writable"
assert_eq "$result_dir" "$TEST_BASE_DIR/$PAIR1" "create_session_dir outputs the session dir path"

# TC: base dir is created even if it doesn't exist yet.
# Run in a subshell so the TALK_SESSIONS_BASE override does NOT bleed into
# the outer shell (bash 3.2 VAR=val func permanently modifies the outer var).
PAIR2="tc-nobase-$(date +%s)-$$"
NEW_BASE="${TMPDIR:-/tmp}/talk-test-nobase-$$"
nobase_exit=0
( export TALK_SESSIONS_BASE="$NEW_BASE"; create_session_dir "$PAIR2" > /dev/null 2>&1 ) \
    || nobase_exit=$?
assert_success "$nobase_exit" "create_session_dir creates base dir if it doesn't exist"
assert_dir_exists "$NEW_BASE/$PAIR2" "nested session dir created even when base was absent"
rm -rf "$NEW_BASE"

# TC: fails gracefully on empty pair_code
bad_exit=0
create_session_dir "" > /dev/null 2>&1 || bad_exit=$?
assert_fail "$bad_exit" "create_session_dir fails on empty pair_code"

# ---------------------------------------------------------------------------
# Group: atomic_write_session_json
# ---------------------------------------------------------------------------
printf '\n# --- atomic_write_session_json ---\n'

PAIR3="tc-json-$(date +%s)-$$"
create_session_dir "$PAIR3" > /dev/null 2>&1 || true
MSG_LOG="$TEST_BASE_DIR/$PAIR3/messages.log"

write_exit=0
atomic_write_session_json "$PAIR3" "waiting" "agent-A" "null" "$MSG_LOG" || write_exit=$?
assert_success "$write_exit" "atomic_write_session_json returns 0 for waiting session"

SESSION_JSON="$TEST_BASE_DIR/$PAIR3/session.json"
assert_file_exists "$SESSION_JSON" "session.json created"

json_content=""
json_content="$(/usr/bin/jq -c '.' "$SESSION_JSON" 2>/dev/null)" || true
assert_json_field "$json_content" '.pair_code'         "$PAIR3"     "session.json has correct pair_code"
assert_json_field "$json_content" '.status'            "waiting"    "session.json status=waiting"
assert_json_field "$json_content" '.initiator'         "agent-A"    "session.json has initiator"
assert_json_field "$json_content" '.peer'              "null"       "session.json peer=null initially"
assert_json_field "$json_content" '.message_log_path'  "$MSG_LOG"   "session.json has message_log_path"
created_at="$(/usr/bin/jq -r '.created_at' "$SESSION_JSON" 2>/dev/null)" || true
assert_contains "$created_at" "T" "session.json created_at is ISO8601 (contains T separator)"

# TC: update to connected with peer name
upd_exit=0
atomic_write_session_json "$PAIR3" "connected" "agent-A" "agent-B" "$MSG_LOG" || upd_exit=$?
assert_success "$upd_exit" "atomic_write_session_json returns 0 for connected update"
json_upd="$(/usr/bin/jq -c '.' "$SESSION_JSON" 2>/dev/null)" || true
assert_json_field "$json_upd" '.status' "connected" "session.json status updated to connected"
assert_json_field "$json_upd" '.peer'   "agent-B"   "session.json peer updated to agent-B"

# TC: no stale .tmp. files remain after successful write
stale_count="$(find "$TEST_BASE_DIR/$PAIR3" -name "session.json.tmp.*" 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "$stale_count" "0" "no stale tmp files remain after successful atomic write"

# TC: output is valid JSON (parseable by jq)
parse_exit=0
/usr/bin/jq '.' "$SESSION_JSON" > /dev/null 2>&1 || parse_exit=$?
assert_success "$parse_exit" "session.json is valid JSON"

# TC: fails on empty pair_code
bad_json_exit=0
atomic_write_session_json "" "waiting" "agent-A" "null" "/tmp/x.log" > /dev/null 2>&1 || bad_json_exit=$?
assert_fail "$bad_json_exit" "atomic_write_session_json fails on empty pair_code"

# ---------------------------------------------------------------------------
# Group: talk_fail (errors.sh)
# ---------------------------------------------------------------------------
printf '\n# --- talk_fail ---\n'

fail_exit=0
stderr_out="$(talk_fail "ERR_TALK_MISSING_QUESTION" "Test error message" 2>&1)" || fail_exit=$?
assert_fail "$fail_exit" "talk_fail exits non-zero"
assert_contains "$stderr_out" "ERR_TALK_MISSING_QUESTION" "talk_fail includes error code in stderr"
assert_contains "$stderr_out" "Test error message" "talk_fail includes message text in stderr"

# ---------------------------------------------------------------------------
# Group: retry_on_failure (errors.sh)
# ---------------------------------------------------------------------------
printf '\n# --- retry_on_failure ---\n'

_attempt_count=0
_fail_twice() {
    _attempt_count=$((_attempt_count + 1))
    if [ "$_attempt_count" -lt 3 ]; then
        return 1
    fi
    return 0
}

_attempt_count=0
retry_exit=0
retry_on_failure _fail_twice > /dev/null 2>&1 || retry_exit=$?
assert_success "$retry_exit" "retry_on_failure succeeds when function passes on 3rd attempt"
assert_eq "$_attempt_count" "3" "retry_on_failure called the function exactly 3 times"

_always_fail() { return 1; }
retry_fail_exit=0
retry_on_failure _always_fail > /dev/null 2>&1 || retry_fail_exit=$?
assert_fail "$retry_fail_exit" "retry_on_failure returns non-zero when all 3 attempts fail"

# ---------------------------------------------------------------------------
finish_tests
