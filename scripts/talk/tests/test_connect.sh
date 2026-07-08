#!/usr/bin/env sh
# Tests for scripts/talk/connect.sh
#
# Covers:
#   TC-002: happy path — connect to a waiting session → exit 0, opening message
#           in stdout, session.json status=connected, peer set, initiator/
#           pair_code/created_at unchanged.
#   TC-007: pair code not found → exit 1, stderr contains ERR_TALK_SESSION_NOT_FOUND,
#           no directory created.
#   TC-008: session already connected (full) → exit 1, stderr contains
#           ERR_TALK_SESSION_FULL, session.json.peer unchanged.
#   also:   ended session → exit 1, stderr contains ERR_TALK_SESSION_ENDED.
#
# Fixtures for TC-008 and the ended-session case are built by creating a
# waiting session via new.sh and then patching session.json directly with jq
# (no need to source lib files in this process).
#
# NOTE: do NOT use set -e — tests must observe failure, not abort on it.

TESTS_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)" || {
    printf 'FATAL: cannot determine tests dir\n' >&2; exit 1
}
TALK_DIR="$(cd "$TESTS_DIR/.." 2>/dev/null && pwd)" || {
    printf 'FATAL: talk dir not found at %s/..\n' "$TESTS_DIR" >&2; exit 1
}
CONNECT_SH="$TALK_DIR/connect.sh"
NEW_SH="$TALK_DIR/new.sh"

# Load test helpers
. "$TESTS_DIR/helpers.sh"

# Use an isolated temp dir as sessions base to avoid polluting ~/.claude/
TEST_BASE_DIR="${TMPDIR:-/tmp}/talk-test-connect-$$"
mkdir -p "$TEST_BASE_DIR"
export TALK_SESSIONS_BASE="$TEST_BASE_DIR"

cleanup() {
    rm -rf "$TEST_BASE_DIR"
}
trap cleanup EXIT INT TERM

printf '# test_connect.sh — /talk:connect command handler\n'
printf '# CONNECT_SH: %s\n' "$CONNECT_SH"
printf '# NEW_SH:     %s\n' "$NEW_SH"
printf '# TALK_SESSIONS_BASE: %s\n' "$TEST_BASE_DIR"
printf '\n'

# ---------------------------------------------------------------------------
# Guard: both scripts must exist.
# ---------------------------------------------------------------------------
if [ ! -f "$NEW_SH" ]; then
    printf 'not ok 0 - FATAL: %s not found — cannot run tests\n' "$NEW_SH" >&2
    exit 1
fi
if [ ! -f "$CONNECT_SH" ]; then
    printf 'not ok 0 - FATAL: %s not found — cannot run tests\n' "$CONNECT_SH" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Helper: create a waiting session via new.sh; print its pair code to stdout.
# ---------------------------------------------------------------------------
_create_waiting_session() {
    local question="$1"
    local dir_before
    local dir_after
    local pair_code

    # Count dirs before so we can find the new one even if base already has dirs
    dir_before="$(find "$TEST_BASE_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort)"

    TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$NEW_SH" "$question" > /dev/null 2>&1

    dir_after="$(find "$TEST_BASE_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort)"

    # The newly created directory is the difference between after and before
    pair_code="$(printf '%s\n%s\n' "$dir_before" "$dir_after" | sort | uniq -u | grep -v '^$' | head -1 | xargs basename 2>/dev/null)"
    printf '%s\n' "$pair_code"
}

# ---------------------------------------------------------------------------
# Helper: patch session.json status (and optionally peer) via jq + mv.
# Preserves all existing fields; only overwrites status and peer.
# Usage: _patch_session_status <pair_code> <new_status> [<peer_value>]
# ---------------------------------------------------------------------------
_patch_session_status() {
    local pair_code="$1"
    local new_status="$2"
    local new_peer="${3:-null}"
    local session_dir="$TEST_BASE_DIR/$pair_code"
    local session_json="$session_dir/session.json"
    local tmp_file="$session_dir/session.json.tmp.patch.$$"

    # Build peer JSON value
    local peer_json
    if [ "$new_peer" = "null" ] || [ -z "$new_peer" ]; then
        peer_json="null"
    else
        peer_json="\"$new_peer\""
    fi

    /usr/bin/jq \
        --arg status "$new_status" \
        --argjson peer "$peer_json" \
        '. + {status: $status, peer: $peer}' \
        "$session_json" > "$tmp_file" 2>/dev/null && mv -f "$tmp_file" "$session_json"
}

# ---------------------------------------------------------------------------
# Group: TC-007 — pair code not found
# ---------------------------------------------------------------------------
printf '# --- TC-007: pair code not found ---\n'

dir_count_before="$(find "$TEST_BASE_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"

tc007_exit=0
tc007_stderr="$(TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$CONNECT_SH" "doesnotexist" 2>&1 >/dev/null)" \
    || tc007_exit=$?

assert_fail "$tc007_exit" "TC-007: exits non-zero for nonexistent pair code"
assert_contains "$tc007_stderr" "ERR_TALK_SESSION_NOT_FOUND" \
    "TC-007: stderr contains ERR_TALK_SESSION_NOT_FOUND"

# Confirm no directory was created as a side effect
dir_count_after="$(find "$TEST_BASE_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "$dir_count_after" "$dir_count_before" \
    "TC-007: no session directory created for nonexistent pair code"

# ---------------------------------------------------------------------------
# Group: TC-008 — session already full (connected)
# ---------------------------------------------------------------------------
printf '\n# --- TC-008: session already connected ---\n'

# Create a waiting session, then patch it to connected with a known peer
PAIR_FULL="$(_create_waiting_session "TC-008 fixture question")"
if [ -z "$PAIR_FULL" ]; then
    printf 'not ok 0 - FATAL: failed to create TC-008 fixture session\n' >&2
    exit 1
fi
ORIGINAL_PEER="peer-already-connected-$$"
_patch_session_status "$PAIR_FULL" "connected" "$ORIGINAL_PEER"

# Capture the peer value before calling connect (must remain unchanged after)
peer_before="$(/usr/bin/jq -r '.peer // empty' "$TEST_BASE_DIR/$PAIR_FULL/session.json" 2>/dev/null)"

tc008_exit=0
tc008_stderr="$(TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$CONNECT_SH" "$PAIR_FULL" 2>&1 >/dev/null)" \
    || tc008_exit=$?

assert_fail "$tc008_exit" "TC-008: exits non-zero for already-connected session"
assert_contains "$tc008_stderr" "ERR_TALK_SESSION_FULL" \
    "TC-008: stderr contains ERR_TALK_SESSION_FULL"

# Confirm peer field is unchanged (original peer was not overwritten)
peer_after="$(/usr/bin/jq -r '.peer // empty' "$TEST_BASE_DIR/$PAIR_FULL/session.json" 2>/dev/null)"
assert_eq "$peer_after" "$peer_before" \
    "TC-008: session.json.peer unchanged after rejected connect"

# ---------------------------------------------------------------------------
# Group: ended session
# ---------------------------------------------------------------------------
printf '\n# --- ended session ---\n'

PAIR_ENDED="$(_create_waiting_session "ended fixture question")"
if [ -z "$PAIR_ENDED" ]; then
    printf 'not ok 0 - FATAL: failed to create ended fixture session\n' >&2
    exit 1
fi
_patch_session_status "$PAIR_ENDED" "ended"

tc_ended_exit=0
tc_ended_stderr="$(TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$CONNECT_SH" "$PAIR_ENDED" 2>&1 >/dev/null)" \
    || tc_ended_exit=$?

assert_fail "$tc_ended_exit" "ended session: exits non-zero"
assert_contains "$tc_ended_stderr" "ERR_TALK_SESSION_ENDED" \
    "ended session: stderr contains ERR_TALK_SESSION_ENDED"

# ---------------------------------------------------------------------------
# Group: TC-002 — happy path
# ---------------------------------------------------------------------------
printf '\n# --- TC-002: happy path connect to waiting session ---\n'

OPENING_QUESTION="Hãy review hàm X cho tôi"

# Create waiting session via new.sh
PAIR_CONNECT="$(_create_waiting_session "$OPENING_QUESTION")"
if [ -z "$PAIR_CONNECT" ]; then
    printf 'not ok 0 - FATAL: failed to create TC-002 fixture session\n' >&2
    exit 1
fi

SESSION_JSON_CONNECT="$TEST_BASE_DIR/$PAIR_CONNECT/session.json"

# Capture pre-connect values that must remain unchanged after connect
created_at_before="$(/usr/bin/jq -r '.created_at // empty' "$SESSION_JSON_CONNECT" 2>/dev/null)"
initiator_before="$(/usr/bin/jq -r '.initiator // empty' "$SESSION_JSON_CONNECT" 2>/dev/null)"
pair_code_before="$(/usr/bin/jq -r '.pair_code // empty' "$SESSION_JSON_CONNECT" 2>/dev/null)"

# Run connect.sh; capture stdout and stderr separately
_stderr_tmp="$TEST_BASE_DIR/_tc002_stderr_$$"
tc002_exit=0
tc002_stdout="$(TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$CONNECT_SH" "$PAIR_CONNECT" \
    2>"$_stderr_tmp")" || tc002_exit=$?
tc002_stderr="$(cat "$_stderr_tmp" 2>/dev/null)"
rm -f "$_stderr_tmp"

assert_success "$tc002_exit" "TC-002: exits 0 on successful connect to waiting session"

# Opening message content must appear in stdout
assert_contains "$tc002_stdout" "$OPENING_QUESTION" \
    "TC-002: stdout contains the opening message content"

# Confirm "connected" confirmation appears in stdout
assert_contains "$tc002_stdout" "Đã kết nối" \
    "TC-002: stdout contains connection confirmation"

# Verify session.json updated correctly
json_after="$(/usr/bin/jq -c '.' "$SESSION_JSON_CONNECT" 2>/dev/null)"

assert_json_field "$json_after" '.status' "connected" \
    "TC-002: session.json status=connected after connect"

# peer must be set (non-null, non-empty)
peer_after_connect="$(/usr/bin/jq -r '.peer // empty' "$SESSION_JSON_CONNECT" 2>/dev/null)"
TEST_NUM=$((TEST_NUM + 1))
if [ -n "$peer_after_connect" ] && [ "$peer_after_connect" != "null" ]; then
    printf 'ok %d - TC-002: session.json.peer is set after connect\n' "$TEST_NUM"
    PASS_COUNT=$((PASS_COUNT + 1))
else
    printf 'not ok %d - TC-002: session.json.peer is set after connect\n' "$TEST_NUM"
    printf '#   got: "%s"\n' "$peer_after_connect"
    FAIL_COUNT=$((FAIL_COUNT + 1))
fi

# Fields that must be preserved: pair_code, initiator, created_at
assert_json_field "$json_after" '.pair_code' "$pair_code_before" \
    "TC-002: session.json pair_code unchanged after connect"
assert_json_field "$json_after" '.initiator' "$initiator_before" \
    "TC-002: session.json initiator unchanged after connect"
assert_json_field "$json_after" '.created_at' "$created_at_before" \
    "TC-002: session.json created_at unchanged after connect"

# ---------------------------------------------------------------------------
finish_tests
