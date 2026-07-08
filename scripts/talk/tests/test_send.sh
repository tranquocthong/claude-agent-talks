#!/usr/bin/env sh
# Tests for scripts/talk/send.sh
#
# Covers:
#   TC-004 (building blocks):
#     - send.sh identifies caller as initiator when _TALK_CALLER_PID matches
#       session.json.initiator → sender=initiator recorded in messages.log.
#     - send.sh identifies caller as peer when _TALK_CALLER_PID matches
#       session.json.peer → sender=peer recorded in messages.log.
#     - sequence_number increments correctly across multiple sends from both roles.
#   TC-009:
#     - send to a session with status=ended → exit 1, ERR_TALK_SESSION_ENDED in
#       stderr, messages.log line count unchanged.
#   Unrecognized caller (_TALK_CALLER_PID matches neither initiator nor peer)
#     → non-zero exit, no line appended to messages.log.
#   Missing / empty arguments → plain non-zero exit, no message written.
#   Nonexistent pair_code → ERR_TALK_SESSION_NOT_FOUND in stderr.
#
# Testability design: send.sh reads caller identity from
# ${_TALK_CALLER_PID:-$PPID}. Tests set _TALK_CALLER_PID in the environment
# to simulate different roles without requiring two separate real processes.
# Session fixtures are created via new.sh and then patched (jq + mv) to set
# known initiator and peer PID values independent of actual process PIDs.
#
# NOTE: do NOT use set -e — tests must observe failure, not abort on it.

TESTS_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)" || {
    printf 'FATAL: cannot determine tests dir\n' >&2; exit 1
}
TALK_DIR="$(cd "$TESTS_DIR/.." 2>/dev/null && pwd)" || {
    printf 'FATAL: talk dir not found at %s/..\n' "$TESTS_DIR" >&2; exit 1
}
SEND_SH="$TALK_DIR/send.sh"
NEW_SH="$TALK_DIR/new.sh"

# Load test helpers
. "$TESTS_DIR/helpers.sh"

# Isolated temp dir — avoid polluting ~/.claude/
TEST_BASE_DIR="${TMPDIR:-/tmp}/talk-test-send-$$"
mkdir -p "$TEST_BASE_DIR"
export TALK_SESSIONS_BASE="$TEST_BASE_DIR"

cleanup() {
    rm -rf "$TEST_BASE_DIR"
}
trap cleanup EXIT INT TERM

printf '# test_send.sh — /talk:send command handler\n'
printf '# SEND_SH: %s\n' "$SEND_SH"
printf '# NEW_SH:  %s\n' "$NEW_SH"
printf '# TALK_SESSIONS_BASE: %s\n' "$TEST_BASE_DIR"
printf '\n'

# ---------------------------------------------------------------------------
# Guard: both scripts must exist.
# ---------------------------------------------------------------------------
if [ ! -f "$SEND_SH" ]; then
    printf 'not ok 0 - FATAL: %s not found — cannot run tests\n' "$SEND_SH"
    exit 1
fi
if [ ! -f "$NEW_SH" ]; then
    printf 'not ok 0 - FATAL: %s not found — cannot run tests\n' "$NEW_SH"
    exit 1
fi

# ---------------------------------------------------------------------------
# Known fake PID values used across all fixture sessions.
# These are arbitrary numeric strings that will NOT match any live process,
# allowing reliable comparison without needing two real separate processes.
# ---------------------------------------------------------------------------
TEST_INITIATOR_PID="89111"
TEST_PEER_PID="89222"

# ---------------------------------------------------------------------------
# Helper: create a connected session fixture with known initiator/peer PIDs.
#
# Steps:
#   1. Run new.sh to get a real pair_code and messages.log with seq=1.
#   2. Patch session.json: initiator=TEST_INITIATOR_PID, peer=TEST_PEER_PID,
#      status=connected.
#
# Output: the pair_code (via stdout).
#
# Usage: pair_code="$(_create_connected_session "question")"
# ---------------------------------------------------------------------------
_create_connected_session() {
    local question="$1"
    local dir_before dir_after pair_code session_json tmp_file

    dir_before="$(find "$TEST_BASE_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort)"

    TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$NEW_SH" "$question" >/dev/null 2>&1

    dir_after="$(find "$TEST_BASE_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort)"

    pair_code="$(printf '%s\n%s\n' "$dir_before" "$dir_after" \
        | sort | uniq -u | grep -v '^$' | head -1 | xargs basename 2>/dev/null)"

    if [ -z "$pair_code" ]; then
        printf 'FATAL: _create_connected_session: failed to find new pair_code\n' >&2
        return 1
    fi

    session_json="$TEST_BASE_DIR/$pair_code/session.json"
    tmp_file="$TEST_BASE_DIR/$pair_code/session.json.tmp.patch.$$"

    # Patch: override initiator and peer with known test PIDs; set status=connected.
    # This decouples the test from actual process-hierarchy PIDs so _TALK_CALLER_PID
    # overrides are fully predictable.
    /usr/bin/jq \
        --arg status    "connected"           \
        --arg initiator "$TEST_INITIATOR_PID" \
        --arg peer      "$TEST_PEER_PID"      \
        '. + {status: $status, initiator: $initiator, peer: $peer}' \
        "$session_json" > "$tmp_file" 2>/dev/null \
        && mv -f "$tmp_file" "$session_json" 2>/dev/null

    printf '%s\n' "$pair_code"
}

# ---------------------------------------------------------------------------
# Helper: patch session status only (preserves other fields).
# ---------------------------------------------------------------------------
_patch_session_status() {
    local pair_code="$1"
    local new_status="$2"
    local session_json="$TEST_BASE_DIR/$pair_code/session.json"
    local tmp_file="$TEST_BASE_DIR/$pair_code/session.json.tmp.patch.$$"

    /usr/bin/jq --arg status "$new_status" \
        '. + {status: $status}' \
        "$session_json" > "$tmp_file" 2>/dev/null \
        && mv -f "$tmp_file" "$session_json" 2>/dev/null
}

# ===========================================================================
# Group: missing / empty arguments
# ===========================================================================
printf '# --- missing / empty arguments ---\n'

# No arguments at all
no_args_exit=0
no_args_stderr="$(TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$SEND_SH" 2>&1 >/dev/null)" \
    || no_args_exit=$?
assert_fail "$no_args_exit" "no args → exits non-zero"

# pair_code provided but content is missing
no_content_exit=0
no_content_stderr="$(TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$SEND_SH" "somecode" 2>&1 >/dev/null)" \
    || no_content_exit=$?
assert_fail "$no_content_exit" "missing content → exits non-zero"

# pair_code provided but content is empty string
empty_content_exit=0
TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$SEND_SH" "somecode" "" >/dev/null 2>&1 \
    || empty_content_exit=$?
assert_fail "$empty_content_exit" "empty content string → exits non-zero"

# ===========================================================================
# Group: session not found
# ===========================================================================
printf '\n# --- session not found ---\n'

notfound_exit=0
notfound_stderr="$(TALK_SESSIONS_BASE="$TEST_BASE_DIR" _TALK_CALLER_PID="$TEST_INITIATOR_PID" \
    sh "$SEND_SH" "doesnotexist" "hello" 2>&1 >/dev/null)" \
    || notfound_exit=$?

assert_fail "$notfound_exit" "nonexistent pair_code → exits non-zero"
assert_contains "$notfound_stderr" "ERR_TALK_SESSION_NOT_FOUND" \
    "nonexistent pair_code → ERR_TALK_SESSION_NOT_FOUND in stderr"

# ===========================================================================
# Group: TC-004 — send from initiator role
# ===========================================================================
printf '\n# --- TC-004: send from initiator role ---\n'

PAIR_A="$(_create_connected_session "TC-004 opening question")"
if [ -z "$PAIR_A" ]; then
    printf 'not ok 0 - FATAL: failed to create TC-004 fixture session\n' >&2
    exit 1
fi

# seq=1 already written by new.sh; this send should produce seq=2
send_init_exit=0
send_init_stdout="$( \
    TALK_SESSIONS_BASE="$TEST_BASE_DIR" \
    _TALK_CALLER_PID="$TEST_INITIATOR_PID" \
    sh "$SEND_SH" "$PAIR_A" "Message from initiator" 2>/dev/null \
)" || send_init_exit=$?

assert_success "$send_init_exit" "TC-004: initiator send returns 0"

line_count_a="$(wc -l < "$TEST_BASE_DIR/$PAIR_A/messages.log" 2>/dev/null | tr -d ' ')"
assert_eq "$line_count_a" "2" "TC-004: messages.log has 2 lines after initiator send (seq 1+2)"

line2_a="$(tail -n1 "$TEST_BASE_DIR/$PAIR_A/messages.log" 2>/dev/null)"
assert_json_field "$line2_a" '.sender'          "initiator"            "TC-004: initiator send → sender=initiator"
assert_json_field "$line2_a" '.sequence_number' "2"                    "TC-004: initiator send → seq=2"
assert_json_field "$line2_a" '.content'         "Message from initiator" "TC-004: initiator send content correct"
assert_json_field "$line2_a" '.type'            "null"                 "TC-004: normal message type=null"

# ===========================================================================
# Group: TC-004 — send from peer role
# ===========================================================================
printf '\n# --- TC-004: send from peer role ---\n'

# Continue with PAIR_A (already has 2 lines); peer send → seq=3
send_peer_exit=0
TALK_SESSIONS_BASE="$TEST_BASE_DIR" \
_TALK_CALLER_PID="$TEST_PEER_PID" \
sh "$SEND_SH" "$PAIR_A" "Message from peer" >/dev/null 2>&1 \
    || send_peer_exit=$?

assert_success "$send_peer_exit" "TC-004: peer send returns 0"

line_count_a2="$(wc -l < "$TEST_BASE_DIR/$PAIR_A/messages.log" 2>/dev/null | tr -d ' ')"
assert_eq "$line_count_a2" "3" "TC-004: messages.log has 3 lines after peer send"

line3_a="$(tail -n1 "$TEST_BASE_DIR/$PAIR_A/messages.log" 2>/dev/null)"
assert_json_field "$line3_a" '.sender'          "peer"             "TC-004: peer send → sender=peer"
assert_json_field "$line3_a" '.sequence_number' "3"               "TC-004: peer send → seq=3"
assert_json_field "$line3_a" '.content'         "Message from peer" "TC-004: peer send content correct"

# ===========================================================================
# Group: TC-004 — sequence_number increments correctly across multiple sends
# ===========================================================================
printf '\n# --- TC-004: sequence increment across multiple sends ---\n'

# Initiator sends again → seq=4
TALK_SESSIONS_BASE="$TEST_BASE_DIR" \
_TALK_CALLER_PID="$TEST_INITIATOR_PID" \
sh "$SEND_SH" "$PAIR_A" "Second initiator message" >/dev/null 2>&1

line4_a="$(tail -n1 "$TEST_BASE_DIR/$PAIR_A/messages.log" 2>/dev/null)"
assert_json_field "$line4_a" '.sequence_number' "4"         "TC-004: seq=4 after fourth line"
assert_json_field "$line4_a" '.sender'          "initiator" "TC-004: fourth line sender=initiator"

# Peer sends again → seq=5
TALK_SESSIONS_BASE="$TEST_BASE_DIR" \
_TALK_CALLER_PID="$TEST_PEER_PID" \
sh "$SEND_SH" "$PAIR_A" "Second peer message" >/dev/null 2>&1

line5_a="$(tail -n1 "$TEST_BASE_DIR/$PAIR_A/messages.log" 2>/dev/null)"
assert_json_field "$line5_a" '.sequence_number' "5"    "TC-004: seq=5 after fifth line"
assert_json_field "$line5_a" '.sender'          "peer" "TC-004: fifth line sender=peer"

total_lines_a="$(wc -l < "$TEST_BASE_DIR/$PAIR_A/messages.log" 2>/dev/null | tr -d ' ')"
assert_eq "$total_lines_a" "5" "TC-004: messages.log has 5 lines total (seq 1..5)"

# ===========================================================================
# Group: TC-009 — send to ended session
# ===========================================================================
printf '\n# --- TC-009: send to ended session ---\n'

PAIR_ENDED="$(_create_connected_session "TC-009 question")"
if [ -z "$PAIR_ENDED" ]; then
    printf 'not ok 0 - FATAL: failed to create TC-009 fixture\n' >&2
    exit 1
fi

# Flip status to ended (simulating /talk:end having run — task 7 not built yet)
_patch_session_status "$PAIR_ENDED" "ended"

line_count_before="$(wc -l < "$TEST_BASE_DIR/$PAIR_ENDED/messages.log" 2>/dev/null | tr -d ' ')"

tc009_exit=0
tc009_stderr="$( \
    TALK_SESSIONS_BASE="$TEST_BASE_DIR" \
    _TALK_CALLER_PID="$TEST_INITIATOR_PID" \
    sh "$SEND_SH" "$PAIR_ENDED" "should not be appended" 2>&1 >/dev/null \
)" || tc009_exit=$?

assert_fail "$tc009_exit" "TC-009: send to ended session exits non-zero"
assert_contains "$tc009_stderr" "ERR_TALK_SESSION_ENDED" \
    "TC-009: stderr mentions ERR_TALK_SESSION_ENDED"

line_count_after="$(wc -l < "$TEST_BASE_DIR/$PAIR_ENDED/messages.log" 2>/dev/null | tr -d ' ')"
assert_eq "$line_count_after" "$line_count_before" \
    "TC-009: messages.log line count unchanged after rejected send"

# ===========================================================================
# Group: unrecognized caller PID
# ===========================================================================
printf '\n# --- unrecognized caller PID ---\n'

PAIR_UNKNOWN="$(_create_connected_session "unrecognized caller question")"
if [ -z "$PAIR_UNKNOWN" ]; then
    printf 'not ok 0 - FATAL: failed to create unrecognized-caller fixture\n' >&2
    exit 1
fi

line_count_before_u="$(wc -l < "$TEST_BASE_DIR/$PAIR_UNKNOWN/messages.log" 2>/dev/null | tr -d ' ')"

unknown_exit=0
unknown_stderr="$( \
    TALK_SESSIONS_BASE="$TEST_BASE_DIR" \
    _TALK_CALLER_PID="99999" \
    sh "$SEND_SH" "$PAIR_UNKNOWN" "unauthorized message" 2>&1 >/dev/null \
)" || unknown_exit=$?

assert_fail "$unknown_exit" "unrecognized caller: exits non-zero"

line_count_after_u="$(wc -l < "$TEST_BASE_DIR/$PAIR_UNKNOWN/messages.log" 2>/dev/null | tr -d ' ')"
assert_eq "$line_count_after_u" "$line_count_before_u" \
    "unrecognized caller: no line appended to messages.log"

# ===========================================================================
finish_tests
