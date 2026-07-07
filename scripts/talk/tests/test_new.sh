#!/usr/bin/env sh
# Tests for scripts/talk/new.sh
#
# Covers:
#   TC-001: happy path — exit 0, pair code in stdout, session.json status=waiting,
#           peer=null, initiator set, messages.log has exactly 1 line with
#           seq=1 sender=initiator content=question.
#   TC-003: missing question — exit non-zero, stderr contains ERR_TALK_MISSING_QUESTION,
#           no session directory created (AC3).
#
# NOTE: do NOT use set -e — tests must observe failure, not abort on it.

TESTS_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)" || {
    printf 'FATAL: cannot determine tests dir\n' >&2; exit 1
}
# scripts/talk/new.sh is one level above the tests dir
TALK_DIR="$(cd "$TESTS_DIR/.." 2>/dev/null && pwd)" || {
    printf 'FATAL: talk dir not found at %s/..\n' "$TESTS_DIR" >&2; exit 1
}
NEW_SH="$TALK_DIR/new.sh"

# Load test helpers
. "$TESTS_DIR/helpers.sh"

# Use an isolated temp dir as sessions base to avoid polluting ~/.claude/
TEST_BASE_DIR="${TMPDIR:-/tmp}/talk-test-new-$$"
mkdir -p "$TEST_BASE_DIR"
export TALK_SESSIONS_BASE="$TEST_BASE_DIR"

cleanup() {
    rm -rf "$TEST_BASE_DIR"
}
trap cleanup EXIT INT TERM

printf '# test_new.sh — /talk:new command handler\n'
printf '# NEW_SH: %s\n' "$NEW_SH"
printf '# TALK_SESSIONS_BASE: %s\n' "$TEST_BASE_DIR"
printf '\n'

# ---------------------------------------------------------------------------
# Guard: new.sh must exist (otherwise all subprocess calls exit 127, which
# makes error-case assertions trivially pass for the wrong reason; we want
# the test to report the real failure).
# ---------------------------------------------------------------------------
if [ ! -f "$NEW_SH" ]; then
    printf 'not ok 0 - FATAL: %s not found — cannot run tests\n' "$NEW_SH" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Group: TC-003 — missing question (validation, no session created)
# ---------------------------------------------------------------------------
printf '# --- TC-003: missing question ---\n'

# Record directory count before any call — must remain 0 after error cases.
dir_count_before="$(find "$TEST_BASE_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"

# Case A: no argument at all
no_arg_exit=0
no_arg_stderr="$(TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$NEW_SH" 2>&1 >/dev/null)" || no_arg_exit=$?
assert_fail "$no_arg_exit" "TC-003 no-arg: exits non-zero"
assert_contains "$no_arg_stderr" "ERR_TALK_MISSING_QUESTION" \
    "TC-003 no-arg: stderr contains ERR_TALK_MISSING_QUESTION"

# Case B: empty string argument
empty_exit=0
empty_stderr="$(TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$NEW_SH" "" 2>&1 >/dev/null)" || empty_exit=$?
assert_fail "$empty_exit" "TC-003 empty-string: exits non-zero"
assert_contains "$empty_stderr" "ERR_TALK_MISSING_QUESTION" \
    "TC-003 empty-string: stderr contains ERR_TALK_MISSING_QUESTION"

# AC3: no session directory created for either error case
dir_count_after_errors="$(find "$TEST_BASE_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "$dir_count_after_errors" "$dir_count_before" \
    "TC-003 AC3: no session directory created after missing-question errors"

# ---------------------------------------------------------------------------
# Group: TC-001 — happy path
# ---------------------------------------------------------------------------
printf '\n# --- TC-001: happy path ---\n'

QUESTION="Hãy review hàm X cho tôi"

# Run new.sh; capture stdout and stderr into separate variables.
# We use a temp file for stderr so it does not intermix with stdout capture.
_stderr_tmp="${TEST_BASE_DIR}/_test_stderr_$$"
happy_exit=0
happy_stdout="$(TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$NEW_SH" "$QUESTION" 2>"$_stderr_tmp")" \
    || happy_exit=$?
happy_stderr="$(cat "$_stderr_tmp" 2>/dev/null)"
rm -f "$_stderr_tmp"

assert_success "$happy_exit" "TC-001: exits 0 with valid question"
assert_contains "$happy_stdout" "Pair code:" "TC-001: stdout contains 'Pair code:'"

# Exactly one session directory must have been created.
dir_count_happy="$(find "$TEST_BASE_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "$dir_count_happy" "1" "TC-001: exactly one session directory created"

# Derive pair code from the created directory name.
PAIR_CODE="$(find "$TEST_BASE_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | \
    while IFS= read -r d; do basename "$d"; done | head -1)"
SESSION_DIR="$TEST_BASE_DIR/$PAIR_CODE"

# The pair code must appear in stdout.
assert_contains "$happy_stdout" "$PAIR_CODE" "TC-001: stdout contains the actual pair code"

# ---------------------------------------------------------------------------
# Verify session.json (FR-002)
# ---------------------------------------------------------------------------
SESSION_JSON="$SESSION_DIR/session.json"
assert_file_exists "$SESSION_JSON" "TC-001: session.json created"

json_content="$(/usr/bin/jq -c '.' "$SESSION_JSON" 2>/dev/null)" || true

assert_json_field "$json_content" '.pair_code' "$PAIR_CODE" \
    "TC-001: session.json pair_code matches directory name"
assert_json_field "$json_content" '.status' "waiting" \
    "TC-001: session.json status=waiting"
assert_json_field "$json_content" '.peer' "null" \
    "TC-001: session.json peer=null"

# Initiator must be non-empty and non-null.
initiator="$(/usr/bin/jq -r '.initiator // empty' "$SESSION_JSON" 2>/dev/null)"
TEST_NUM=$((TEST_NUM + 1))
if [ -n "$initiator" ] && [ "$initiator" != "null" ]; then
    printf 'ok %d - TC-001: session.json initiator is set and non-null\n' "$TEST_NUM"
    PASS_COUNT=$((PASS_COUNT + 1))
else
    printf 'not ok %d - TC-001: session.json initiator is set and non-null\n' "$TEST_NUM"
    printf '#   got: "%s"\n' "$initiator"
    FAIL_COUNT=$((FAIL_COUNT + 1))
fi

# message_log_path should point to messages.log inside the session dir.
assert_json_field "$json_content" '.message_log_path' "$SESSION_DIR/messages.log" \
    "TC-001: session.json message_log_path is correct"

# created_at should be ISO8601 (contains 'T').
created_at="$(/usr/bin/jq -r '.created_at // empty' "$SESSION_JSON" 2>/dev/null)"
assert_contains "$created_at" "T" "TC-001: session.json created_at is ISO8601 (contains T)"

# ---------------------------------------------------------------------------
# Verify messages.log (FR-003)
# ---------------------------------------------------------------------------
MESSAGES_LOG="$SESSION_DIR/messages.log"
assert_file_exists "$MESSAGES_LOG" "TC-001: messages.log created"

line_count="$(wc -l < "$MESSAGES_LOG" 2>/dev/null | tr -d ' ')"
assert_eq "$line_count" "1" "TC-001: messages.log has exactly 1 line"

first_msg="$(/usr/bin/jq -c '.' "$MESSAGES_LOG" 2>/dev/null)"

assert_json_field "$first_msg" '.sequence_number' "1" \
    "TC-001: opening message sequence_number=1"
assert_json_field "$first_msg" '.sender' "initiator" \
    "TC-001: opening message sender=initiator"
assert_json_field "$first_msg" '.content' "$QUESTION" \
    "TC-001: opening message content matches question"
assert_json_field "$first_msg" '.type' "null" \
    "TC-001: opening message type=null"
assert_json_field "$first_msg" '.session_id' "$PAIR_CODE" \
    "TC-001: opening message session_id matches pair code"

# ---------------------------------------------------------------------------
finish_tests
