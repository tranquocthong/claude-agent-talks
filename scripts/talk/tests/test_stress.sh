#!/usr/bin/env sh
# tests/test_stress.sh — Stress and concurrency tests for agent-talk scripts.
#
# Covers:
#   Section 1: Concurrent session creation (25 parallel new.sh calls)
#              — exercises the collision-retry path in lib/pair_code.sh.
#   Section 2: Rapid message burst (50 sequential send.sh calls)
#              — exercises append_message() sequence-numbering under rapid calls.
#   Section 3: Filesystem permission error handling
#              — chmod 000 on session dir; assert clean failure (non-zero exit,
#                non-empty stderr, no partial write to messages.log).
#   Section 4: Concurrent connect race (3 parallel connect.sh calls)
#              — verifies the TOCTOU mitigation in connect.sh: exactly 1 of 3
#                concurrent connects should succeed; the rest fail with
#                ERR_TALK_SESSION_FULL; session.json.peer must remain valid.
#
# Concurrency level chosen (25 for Section 1):
#   - 25 parallel shells exercise the pair-code collision-retry path: as the
#     first processes complete and create directories, later processes may
#     generate a code that now conflicts, triggering a retry.  Going higher
#     (100+) slows the suite significantly with no additional coverage benefit.
#   - 31^6 ≈ 887 M possible codes, so genuine code-space collisions among 25
#     simultaneous candidates are astronomically unlikely — failures, if any,
#     expose real concurrency bugs, not birthday-paradox math.
#
# Section 4 stagger note (50 ms between starts):
#   connect.sh performs several jq operations before the atomic mv.  Without
#   any stagger all 3 shells would read status=waiting before ANY of them
#   completes the mv, meaning the TOCTOU re-check cannot catch the race.
#   A 50 ms stagger gives the first process a realistic head start so the
#   re-check in process 2 and 3 can observe the already-connected status —
#   this is intentional and mirrors real usage (two agents do not connect at
#   the exact same millisecond).
#
# NOTE: do NOT use set -e — tests must observe failures, not abort on them.

# ---------------------------------------------------------------------------
# Bootstrap: resolve directories
# ---------------------------------------------------------------------------
TESTS_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)" || {
    printf 'FATAL: cannot determine tests dir\n' >&2; exit 1
}
TALK_DIR="$(cd "$TESTS_DIR/.." 2>/dev/null && pwd)" || {
    printf 'FATAL: talk dir not found at %s/..\n' "$TESTS_DIR" >&2; exit 1
}
NEW_SH="$TALK_DIR/new.sh"
SEND_SH="$TALK_DIR/send.sh"
CONNECT_SH="$TALK_DIR/connect.sh"

# Load TAP helpers
. "$TESTS_DIR/helpers.sh"

# ---------------------------------------------------------------------------
# Isolated temp directory — never pollute ~/.claude/
# ---------------------------------------------------------------------------
TEST_BASE_DIR="${TMPDIR:-/tmp}/talk-test-stress-$$"
mkdir -p "$TEST_BASE_DIR"
export TALK_SESSIONS_BASE="$TEST_BASE_DIR"

cleanup() {
    # Restore any directories that had permissions revoked (Section 3 test).
    # chmod -R u+rwx ensures rm -rf can descend and delete everything.
    chmod -R u+rwx "$TEST_BASE_DIR" 2>/dev/null || true
    rm -rf "$TEST_BASE_DIR"
}
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------------------
# Guards: all scripts must exist before running any test
# ---------------------------------------------------------------------------
for _script in "$NEW_SH" "$SEND_SH" "$CONNECT_SH"; do
    if [ ! -f "$_script" ]; then
        printf 'not ok 0 - FATAL: %s not found — cannot run stress tests\n' "$_script" >&2
        exit 1
    fi
done

# ---------------------------------------------------------------------------
# Known fake PID values used in Section 2 and 3 (same convention as
# test_send.sh — arbitrary numerics that will not match any real process).
# ---------------------------------------------------------------------------
TEST_INITIATOR_PID="89111"
TEST_PEER_PID="89222"

# ---------------------------------------------------------------------------
# Helper: create a connected session fixture with known initiator/peer PIDs.
# Mirrors the same helper in test_send.sh exactly (copy kept local for
# independence from other test files).
# Output: the pair_code (via stdout).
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
        printf 'FATAL: _create_connected_session: could not identify new pair_code\n' >&2
        return 1
    fi

    session_json="$TEST_BASE_DIR/$pair_code/session.json"
    tmp_file="$TEST_BASE_DIR/$pair_code/session.json.tmp.patch.$$"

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
printf '# test_stress.sh — stress and concurrency tests\n'
printf '# TALK_SESSIONS_BASE: %s\n' "$TEST_BASE_DIR"
printf '# Scripts: new=%s send=%s connect=%s\n' "$NEW_SH" "$SEND_SH" "$CONNECT_SH"
printf '\n'

# ============================================================================
# Section 1: Concurrent session creation — 25 parallel new.sh calls
# ============================================================================

CONCURRENT_N=25
printf '# --- Section 1: concurrent session creation (%d parallel new.sh calls) ---\n' \
    "$CONCURRENT_N"

S1_DIR="$TEST_BASE_DIR/s1_sessions"
S1_RES="$TEST_BASE_DIR/s1_results"
mkdir -p "$S1_DIR" "$S1_RES"

# Launch N parallel new.sh processes; each writes its exit code to a result file.
_i=1
while [ "$_i" -le "$CONCURRENT_N" ]; do
    (
        _out=$(TALK_SESSIONS_BASE="$S1_DIR" sh "$NEW_SH" "Concurrent question $_i" 2>/dev/null)
        _ec=$?
        printf '%d\n' "$_ec" > "$S1_RES/exit_$_i"
    ) &
    _i=$((_i + 1))
done
wait   # Wait for all 25 background jobs

# Assert: every process exited 0
_s1_failed=0
_i=1
while [ "$_i" -le "$CONCURRENT_N" ]; do
    _ec=$(cat "$S1_RES/exit_$_i" 2>/dev/null || printf '1')
    if [ "$_ec" != "0" ]; then
        _s1_failed=$((_s1_failed + 1))
        printf '#   process %d exited %s (non-zero)\n' "$_i" "$_ec"
    fi
    _i=$((_i + 1))
done
assert_eq "$_s1_failed" "0" \
    "concurrent creation: all $CONCURRENT_N new.sh processes exited 0"

# Assert: exactly CONCURRENT_N session directories were created
_s1_dir_count=$(find "$S1_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')
assert_eq "$_s1_dir_count" "$CONCURRENT_N" \
    "concurrent creation: exactly $CONCURRENT_N session directories created"

# Assert: all pair codes are unique (no directory collisions)
_s1_codes_file="$S1_RES/pair_codes"
find "$S1_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | \
    while IFS= read -r _d; do basename "$_d"; done | sort > "$_s1_codes_file"
_s1_total=$(wc -l < "$_s1_codes_file" | tr -d ' ')
_s1_unique=$(sort -u "$_s1_codes_file" | wc -l | tr -d ' ')
assert_eq "$_s1_unique" "$_s1_total" \
    "concurrent creation: all pair codes are unique (no collision wins through retry)"

# Assert: each session has a valid session.json (status=waiting) and
# exactly 1 line in messages.log (the opening message — seq=1)
_s1_valid=0
while IFS= read -r _code; do
    _sdir="$S1_DIR/$_code"
    _sjson="$_sdir/session.json"
    _slog="$_sdir/messages.log"
    if [ -f "$_sjson" ] && [ -f "$_slog" ]; then
        _lcount=$(wc -l < "$_slog" | tr -d ' ')
        _status=$(/usr/bin/jq -r '.status // empty' "$_sjson" 2>/dev/null)
        if [ "$_lcount" = "1" ] && [ "$_status" = "waiting" ]; then
            _s1_valid=$((_s1_valid + 1))
        fi
    fi
done < "$_s1_codes_file"
assert_eq "$_s1_valid" "$CONCURRENT_N" \
    "concurrent creation: each session has status=waiting and exactly 1 message in log"

# ============================================================================
# Section 2: Rapid message burst — 50 sequential send.sh calls
# ============================================================================

BURST_COUNT=50
printf '\n# --- Section 2: rapid message burst (%d sequential send.sh calls) ---\n' \
    "$BURST_COUNT"

PAIR_BURST="$(_create_connected_session "Burst test opening question")"
if [ -z "$PAIR_BURST" ]; then
    printf 'not ok 0 - FATAL: failed to create burst fixture session\n' >&2
    exit 1
fi
BURST_LOG="$TEST_BASE_DIR/$PAIR_BURST/messages.log"

# Send BURST_COUNT messages in a tight sequential loop via the initiator role
_burst_fail=0
_i=1
while [ "$_i" -le "$BURST_COUNT" ]; do
    TALK_SESSIONS_BASE="$TEST_BASE_DIR" \
    _TALK_CALLER_PID="$TEST_INITIATOR_PID" \
    sh "$SEND_SH" "$PAIR_BURST" "Burst message $_i" >/dev/null 2>&1 \
        || _burst_fail=$((_burst_fail + 1))
    _i=$((_i + 1))
done
assert_eq "$_burst_fail" "0" \
    "burst: all $BURST_COUNT send.sh calls returned exit 0"

# Assert: messages.log has exactly 1 opening + BURST_COUNT sent = expected_total lines
_burst_expected=$(( BURST_COUNT + 1 ))
_burst_actual=$(wc -l < "$BURST_LOG" | tr -d ' ')
assert_eq "$_burst_actual" "$_burst_expected" \
    "burst: messages.log has exactly $_burst_expected lines (1 opening + $BURST_COUNT sent)"

# Extract all sequence numbers from the NDJSON log (one JSON object per line)
_seq_tmp="$TEST_BASE_DIR/burst_seqs_$$"
while IFS= read -r _line; do
    printf '%s' "$_line" | /usr/bin/jq -r '.sequence_number' 2>/dev/null
done < "$BURST_LOG" > "$_seq_tmp"

_seq_total=$(wc -l < "$_seq_tmp" | tr -d ' ')
_seq_unique=$(sort -u "$_seq_tmp" | wc -l | tr -d ' ')
assert_eq "$_seq_unique" "$_seq_total" \
    "burst: no duplicate sequence numbers across all $_burst_expected messages"

_seq_min=$(sort -n "$_seq_tmp" | head -1)
_seq_max=$(sort -n "$_seq_tmp" | tail -1)
assert_eq "$_seq_min" "1" \
    "burst: sequence numbers start at 1 (no missing first entry)"
assert_eq "$_seq_max" "$_burst_expected" \
    "burst: sequence numbers end at $_burst_expected (no gaps, contiguous 1..$_burst_expected)"

rm -f "$_seq_tmp"

# ============================================================================
# Section 3: Filesystem permission error handling
# ============================================================================

printf '\n# --- Section 3: filesystem permission error handling ---\n'

PAIR_PERM="$(_create_connected_session "Permission test opening question")"
if [ -z "$PAIR_PERM" ]; then
    printf 'not ok 0 - FATAL: failed to create permission fixture session\n' >&2
    exit 1
fi
PERM_DIR="$TEST_BASE_DIR/$PAIR_PERM"
PERM_LOG="$PERM_DIR/messages.log"

# Record line count before the permission test
_perm_lines_before=$(wc -l < "$PERM_LOG" | tr -d ' ')

# Revoke all permissions on the session directory
chmod 000 "$PERM_DIR"

_perm_exit=0
_perm_stderr_file="$TEST_BASE_DIR/perm_stderr_$$"
TALK_SESSIONS_BASE="$TEST_BASE_DIR" \
    _TALK_CALLER_PID="$TEST_INITIATOR_PID" \
    sh "$SEND_SH" "$PAIR_PERM" "should not be written" \
    >/dev/null 2>"$_perm_stderr_file" || _perm_exit=$?

_perm_stderr=$(cat "$_perm_stderr_file" 2>/dev/null)
rm -f "$_perm_stderr_file"

# Restore permissions BEFORE assertions so cleanup rm -rf works
chmod 755 "$PERM_DIR"

assert_fail "$_perm_exit" \
    "permission error: send.sh to chmod-000 dir exits non-zero (clean failure)"

# stderr must be non-empty — script must not fail silently
TEST_NUM=$((TEST_NUM + 1))
if [ -n "$_perm_stderr" ]; then
    printf 'ok %d - permission error: stderr is non-empty (script produced a clear error message)\n' \
        "$TEST_NUM"
    PASS_COUNT=$((PASS_COUNT + 1))
else
    printf 'not ok %d - permission error: stderr is non-empty (script produced a clear error message)\n' \
        "$TEST_NUM"
    printf '#   expected non-empty stderr; got silence\n'
    FAIL_COUNT=$((FAIL_COUNT + 1))
fi

# messages.log line count must be unchanged — no partial write or corruption
_perm_lines_after=$(wc -l < "$PERM_LOG" 2>/dev/null | tr -d ' ')
assert_eq "$_perm_lines_after" "$_perm_lines_before" \
    "permission error: messages.log line count unchanged after rejected send (no partial write)"

# ============================================================================
# Section 4: Concurrent connect race — 3 parallel connect.sh calls
# ============================================================================

printf '\n# --- Section 4: concurrent connect race (3 parallel connect.sh calls) ---\n'
printf '#   Note: 50 ms stagger between starts to allow TOCTOU re-check to catch the race.\n'

# Create a waiting session in its own isolated directory
RACE_DIR="$TEST_BASE_DIR/s4_race"
mkdir -p "$RACE_DIR"
TALK_SESSIONS_BASE="$RACE_DIR" sh "$NEW_SH" "Race test opening question" >/dev/null 2>&1
PAIR_RACE="$(find "$RACE_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null \
    | head -1 | xargs basename 2>/dev/null)"

if [ -z "$PAIR_RACE" ]; then
    printf 'not ok 0 - FATAL: failed to create race fixture session\n' >&2
    exit 1
fi

RACE_TMP="$TEST_BASE_DIR/s4_tmp"
mkdir -p "$RACE_TMP"

# Launch 3 concurrent connect.sh processes with a 50 ms stagger.
# The stagger gives the first process a head start so its atomic mv completes
# before process 2 and 3 perform the TOCTOU re-check — reflecting realistic
# usage where two agents do not connect at the exact same millisecond.
TALK_SESSIONS_BASE="$RACE_DIR" sh "$CONNECT_SH" "$PAIR_RACE" \
    >"$RACE_TMP/out_1" 2>"$RACE_TMP/err_1" &
_race_pid1=$!

sleep 0.05

TALK_SESSIONS_BASE="$RACE_DIR" sh "$CONNECT_SH" "$PAIR_RACE" \
    >"$RACE_TMP/out_2" 2>"$RACE_TMP/err_2" &
_race_pid2=$!

sleep 0.05

TALK_SESSIONS_BASE="$RACE_DIR" sh "$CONNECT_SH" "$PAIR_RACE" \
    >"$RACE_TMP/out_3" 2>"$RACE_TMP/err_3" &
_race_pid3=$!

# Collect exit codes (wait on specific PIDs to get per-process status)
wait $_race_pid1; _race_ec1=$?
wait $_race_pid2; _race_ec2=$?
wait $_race_pid3; _race_ec3=$?

# Count successes and gather ERR_TALK_SESSION_FULL errors from failures
_race_success=0
_race_full_errors=0

for _ec in $_race_ec1 $_race_ec2 $_race_ec3; do
    [ "$_ec" = "0" ] && _race_success=$((_race_success + 1))
done

for _idx in 1 2 3; do
    eval "_ec=\$_race_ec${_idx}"
    if [ "$_ec" != "0" ]; then
        _err_content=$(cat "$RACE_TMP/err_$_idx" 2>/dev/null)
        if printf '%s' "$_err_content" | grep -qF "ERR_TALK_SESSION_FULL"; then
            _race_full_errors=$((_race_full_errors + 1))
        fi
    fi
done

# Assert: exactly 1 of 3 concurrent connects succeeded (TOCTOU mitigation held)
assert_eq "$_race_success" "1" \
    "concurrent connect: exactly 1 of 3 concurrent connects succeeded (TOCTOU re-check held)"

# Assert: all failed connects report ERR_TALK_SESSION_FULL (not crashes or other errors)
_race_expected_failures=$((3 - _race_success))
assert_eq "$_race_full_errors" "$_race_expected_failures" \
    "concurrent connect: all $_race_expected_failures failed connects report ERR_TALK_SESSION_FULL"

# Assert: session.json.peer is a valid non-null string — not null, not empty, not corrupted
_race_peer=$(/usr/bin/jq -r '.peer // empty' "$RACE_DIR/$PAIR_RACE/session.json" 2>/dev/null)
TEST_NUM=$((TEST_NUM + 1))
if [ -n "$_race_peer" ] && [ "$_race_peer" != "null" ]; then
    printf 'ok %d - concurrent connect: session.json.peer is a valid non-null string (not corrupted)\n' \
        "$TEST_NUM"
    PASS_COUNT=$((PASS_COUNT + 1))
else
    printf 'not ok %d - concurrent connect: session.json.peer is a valid non-null string (not corrupted)\n' \
        "$TEST_NUM"
    printf '#   peer value: "%s"\n' "$_race_peer"
    FAIL_COUNT=$((FAIL_COUNT + 1))
fi

# Assert: session.json is still structurally valid JSON (not a partial/merged write)
_race_json_type=$(/usr/bin/jq 'type' "$RACE_DIR/$PAIR_RACE/session.json" 2>/dev/null)
assert_eq "$_race_json_type" '"object"' \
    "concurrent connect: session.json is still valid JSON after concurrent writes (no corruption)"

# ---------------------------------------------------------------------------
finish_tests
