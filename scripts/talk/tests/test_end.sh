#!/usr/bin/env sh
# Tests for scripts/talk/end.sh
#
# Covers:
#   TC-005 (FR-010, FR-011): /talk:end by initiator on a connected session →
#     exit 0, session.json status=ended, sentinel row appended with
#     sender=initiator, type=session_ended, content=null, correct
#     sequence_number; pair_code/created_at/initiator/peer preserved.
#   TC-006 (FR-010, FR-011): /talk:end by peer on a connected session →
#     same outcome with sender=peer.
#   Idempotent: call end.sh on an already-ended session → exit 0, friendly
#     message in stdout, messages.log line count UNCHANGED (no duplicate
#     sentinel), session.json unchanged.
#   Unrecognized caller (PID matches neither initiator nor peer) → exit 1,
#     no line appended to messages.log (mirrors send.sh behavior).
#   Not-found pair_code → ERR_TALK_SESSION_NOT_FOUND in stderr, exit 1.
#
# Testability design: end.sh reads caller identity from
# ${_TALK_CALLER_PID:-$(get_stable_agent_id)}. Tests set _TALK_CALLER_PID
# in the environment to simulate different roles without requiring two
# separate real processes. Session fixtures are created via new.sh and then
# patched (jq + mv) to set known initiator/peer PID values.
#
# NOTE: do NOT use set -e — tests must observe failure, not abort on it.

TESTS_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)" || {
    printf 'FATAL: cannot determine tests dir\n' >&2; exit 1
}
TALK_DIR="$(cd "$TESTS_DIR/.." 2>/dev/null && pwd)" || {
    printf 'FATAL: talk dir not found at %s/..\n' "$TESTS_DIR" >&2; exit 1
}
END_SH="$TALK_DIR/end.sh"
NEW_SH="$TALK_DIR/new.sh"

# Load test helpers (TAP-style output)
. "$TESTS_DIR/helpers.sh"

# Isolated temp dir — avoid polluting ~/.claude/talk-sessions/
TEST_BASE_DIR="${TMPDIR:-/tmp}/talk-test-end-$$"
mkdir -p "$TEST_BASE_DIR"
export TALK_SESSIONS_BASE="$TEST_BASE_DIR"

cleanup() {
    rm -rf "$TEST_BASE_DIR"
}
trap cleanup EXIT INT TERM

printf '# test_end.sh — /talk:end command handler (FR-010, FR-011)\n'
printf '# END_SH: %s\n' "$END_SH"
printf '# NEW_SH: %s\n' "$NEW_SH"
printf '# TALK_SESSIONS_BASE: %s\n' "$TEST_BASE_DIR"
printf '\n'

# ---------------------------------------------------------------------------
# Guard: both scripts must exist.
# ---------------------------------------------------------------------------
if [ ! -f "$END_SH" ]; then
    printf 'not ok 0 - FATAL: %s not found — cannot run tests\n' "$END_SH"
    exit 1
fi
if [ ! -f "$NEW_SH" ]; then
    printf 'not ok 0 - FATAL: %s not found — cannot run tests\n' "$NEW_SH"
    exit 1
fi

# ---------------------------------------------------------------------------
# Known fake PID values used across all fixture sessions.
# Arbitrary numeric strings that will NOT match any live process.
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
# Output: pair_code via stdout.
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
    /usr/bin/jq \
        --arg status    "connected"           \
        --arg initiator "$TEST_INITIATOR_PID" \
        --arg peer      "$TEST_PEER_PID"      \
        '. + {status: $status, initiator: $initiator, peer: $peer}' \
        "$session_json" > "$tmp_file" 2>/dev/null \
        && mv -f "$tmp_file" "$session_json" 2>/dev/null

    printf '%s\n' "$pair_code"
}

# ===========================================================================
# Group: not-found pair_code → ERR_TALK_SESSION_NOT_FOUND
# ===========================================================================
printf '# --- not-found pair_code ---\n'

notfound_exit=0
notfound_stderr="$(TALK_SESSIONS_BASE="$TEST_BASE_DIR" \
    _TALK_CALLER_PID="$TEST_INITIATOR_PID" \
    sh "$END_SH" "doesnotexist" 2>&1 >/dev/null)" \
    || notfound_exit=$?

assert_fail "$notfound_exit" "nonexistent pair_code → exits non-zero"
assert_contains "$notfound_stderr" "ERR_TALK_SESSION_NOT_FOUND" \
    "nonexistent pair_code → ERR_TALK_SESSION_NOT_FOUND in stderr"

# ===========================================================================
# Group: missing argument → plain usage error
# ===========================================================================
printf '\n# --- missing argument ---\n'

noarg_exit=0
TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$END_SH" >/dev/null 2>&1 || noarg_exit=$?
assert_fail "$noarg_exit" "no args → exits non-zero"

# ===========================================================================
# Group: TC-005 — /talk:end by initiator on connected session
# ===========================================================================
printf '\n# --- TC-005: end by initiator ---\n'

PAIR_TC005="$(_create_connected_session "TC-005 opening question")"
if [ -z "$PAIR_TC005" ]; then
    printf 'not ok 0 - FATAL: failed to create TC-005 fixture session\n' >&2
    exit 1
fi

SESSION_JSON_TC005="$TEST_BASE_DIR/$PAIR_TC005/session.json"

# Capture pre-end values that must be preserved
pair_code_before_tc005="$(/usr/bin/jq -r '.pair_code   // empty' "$SESSION_JSON_TC005" 2>/dev/null)"
created_at_before_tc005="$(/usr/bin/jq -r '.created_at // empty' "$SESSION_JSON_TC005" 2>/dev/null)"
initiator_before_tc005="$(/usr/bin/jq -r '.initiator  // empty' "$SESSION_JSON_TC005" 2>/dev/null)"
peer_before_tc005="$(/usr/bin/jq -r '.peer       // empty' "$SESSION_JSON_TC005" 2>/dev/null)"

# Capture line count before (seq=1 only at this point)
lines_before_tc005="$(wc -l < "$TEST_BASE_DIR/$PAIR_TC005/messages.log" 2>/dev/null | tr -d ' ')"

tc005_exit=0
tc005_stdout="$(TALK_SESSIONS_BASE="$TEST_BASE_DIR" \
    _TALK_CALLER_PID="$TEST_INITIATOR_PID" \
    sh "$END_SH" "$PAIR_TC005" 2>/dev/null)" \
    || tc005_exit=$?

assert_success "$tc005_exit" "TC-005: end by initiator exits 0"
assert_contains "$tc005_stdout" "đã kết thúc" \
    "TC-005: stdout contains end-of-session confirmation"
assert_contains "$tc005_stdout" "$PAIR_TC005" \
    "TC-005: stdout contains the pair_code"

# session.json must show status=ended
json_tc005="$(/usr/bin/jq -c '.' "$SESSION_JSON_TC005" 2>/dev/null)"
assert_json_field "$json_tc005" '.status' "ended" \
    "TC-005: session.json status=ended after initiator end"

# Preserved fields
assert_json_field "$json_tc005" '.pair_code'  "$pair_code_before_tc005"  \
    "TC-005: pair_code preserved after end"
assert_json_field "$json_tc005" '.created_at' "$created_at_before_tc005" \
    "TC-005: created_at preserved after end (not regenerated)"
assert_json_field "$json_tc005" '.initiator'  "$initiator_before_tc005"  \
    "TC-005: initiator preserved after end"
assert_json_field "$json_tc005" '.peer'       "$peer_before_tc005"       \
    "TC-005: peer preserved after end"

# Sentinel row appended: messages.log must have one more line
lines_after_tc005="$(wc -l < "$TEST_BASE_DIR/$PAIR_TC005/messages.log" 2>/dev/null | tr -d ' ')"
expected_lines_tc005="$((lines_before_tc005 + 1))"
assert_eq "$lines_after_tc005" "$expected_lines_tc005" \
    "TC-005: messages.log has exactly one more line (the sentinel)"

# Inspect sentinel row fields
sentinel_tc005="$(tail -n1 "$TEST_BASE_DIR/$PAIR_TC005/messages.log" 2>/dev/null)"
assert_json_field "$sentinel_tc005" '.sender'          "initiator"      \
    "TC-005: sentinel sender=initiator"
assert_json_field "$sentinel_tc005" '.type'            "session_ended"  \
    "TC-005: sentinel type=session_ended"
assert_json_field "$sentinel_tc005" '.content'         "null"           \
    "TC-005: sentinel content=null"
expected_seq_tc005="$((lines_before_tc005 + 1))"
actual_seq_tc005="$(/usr/bin/jq -r '.sequence_number // empty' \
    "$TEST_BASE_DIR/$PAIR_TC005/messages.log" 2>/dev/null | tail -1)"
assert_eq "$actual_seq_tc005" "$expected_seq_tc005" \
    "TC-005: sentinel sequence_number is next after existing messages"

# ===========================================================================
# Group: Idempotent — call end.sh on an already-ended session
# ===========================================================================
printf '\n# --- idempotent: already-ended session ---\n'

# PAIR_TC005 is now ended — re-use it
lines_before_idem="$(wc -l < "$TEST_BASE_DIR/$PAIR_TC005/messages.log" 2>/dev/null | tr -d ' ')"
json_before_idem="$(/usr/bin/jq -c '.' "$SESSION_JSON_TC005" 2>/dev/null)"

idem_exit=0
idem_stdout="$(TALK_SESSIONS_BASE="$TEST_BASE_DIR" \
    _TALK_CALLER_PID="$TEST_INITIATOR_PID" \
    sh "$END_SH" "$PAIR_TC005" 2>/dev/null)" \
    || idem_exit=$?

assert_success "$idem_exit" "idempotent: second end call exits 0"

# Friendly message must appear in stdout (not an error)
assert_contains "$idem_stdout" "kết thúc" \
    "idempotent: stdout contains friendly already-ended message"

# messages.log line count must be UNCHANGED (no duplicate sentinel)
lines_after_idem="$(wc -l < "$TEST_BASE_DIR/$PAIR_TC005/messages.log" 2>/dev/null | tr -d ' ')"
assert_eq "$lines_after_idem" "$lines_before_idem" \
    "idempotent: messages.log line count unchanged (no duplicate sentinel)"

# session.json must be unchanged
json_after_idem="$(/usr/bin/jq -c '.' "$SESSION_JSON_TC005" 2>/dev/null)"
assert_eq "$json_after_idem" "$json_before_idem" \
    "idempotent: session.json unchanged after second end call"

# ===========================================================================
# Group: TC-006 — /talk:end by peer on connected session
# ===========================================================================
printf '\n# --- TC-006: end by peer ---\n'

PAIR_TC006="$(_create_connected_session "TC-006 opening question")"
if [ -z "$PAIR_TC006" ]; then
    printf 'not ok 0 - FATAL: failed to create TC-006 fixture session\n' >&2
    exit 1
fi

SESSION_JSON_TC006="$TEST_BASE_DIR/$PAIR_TC006/session.json"
lines_before_tc006="$(wc -l < "$TEST_BASE_DIR/$PAIR_TC006/messages.log" 2>/dev/null | tr -d ' ')"

tc006_exit=0
tc006_stdout="$(TALK_SESSIONS_BASE="$TEST_BASE_DIR" \
    _TALK_CALLER_PID="$TEST_PEER_PID" \
    sh "$END_SH" "$PAIR_TC006" 2>/dev/null)" \
    || tc006_exit=$?

assert_success "$tc006_exit" "TC-006: end by peer exits 0"

# session.json must show status=ended
json_tc006="$(/usr/bin/jq -c '.' "$SESSION_JSON_TC006" 2>/dev/null)"
assert_json_field "$json_tc006" '.status' "ended" \
    "TC-006: session.json status=ended after peer end"

# Sentinel row appended with sender=peer
sentinel_tc006="$(tail -n1 "$TEST_BASE_DIR/$PAIR_TC006/messages.log" 2>/dev/null)"
assert_json_field "$sentinel_tc006" '.sender'  "peer"           \
    "TC-006: sentinel sender=peer"
assert_json_field "$sentinel_tc006" '.type'    "session_ended"  \
    "TC-006: sentinel type=session_ended"
assert_json_field "$sentinel_tc006" '.content' "null"           \
    "TC-006: sentinel content=null"

# Line count incremented by exactly 1
lines_after_tc006="$(wc -l < "$TEST_BASE_DIR/$PAIR_TC006/messages.log" 2>/dev/null | tr -d ' ')"
assert_eq "$lines_after_tc006" "$((lines_before_tc006 + 1))" \
    "TC-006: messages.log has exactly one more line (sentinel)"

# ===========================================================================
# Group: unrecognized caller PID — mirrors send.sh behavior
# ===========================================================================
printf '\n# --- unrecognized caller PID ---\n'

PAIR_UNKNOWN="$(_create_connected_session "unrecognized caller question")"
if [ -z "$PAIR_UNKNOWN" ]; then
    printf 'not ok 0 - FATAL: failed to create unrecognized-caller fixture\n' >&2
    exit 1
fi

lines_before_unknown="$(wc -l < "$TEST_BASE_DIR/$PAIR_UNKNOWN/messages.log" 2>/dev/null | tr -d ' ')"

unknown_exit=0
unknown_stderr="$(TALK_SESSIONS_BASE="$TEST_BASE_DIR" \
    _TALK_CALLER_PID="99999" \
    sh "$END_SH" "$PAIR_UNKNOWN" 2>&1 >/dev/null)" \
    || unknown_exit=$?

assert_fail "$unknown_exit" "unrecognized caller: exits non-zero"

lines_after_unknown="$(wc -l < "$TEST_BASE_DIR/$PAIR_UNKNOWN/messages.log" 2>/dev/null | tr -d ' ')"
assert_eq "$lines_after_unknown" "$lines_before_unknown" \
    "unrecognized caller: no line appended to messages.log"

# ===========================================================================
finish_tests
