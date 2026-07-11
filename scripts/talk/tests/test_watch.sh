#!/usr/bin/env sh
# Tests for scripts/talk/watch.sh
#
# Covers FR-008 (background watcher fires attention), FR-011 (session_ended
# sentinel wakes watcher), NFR-001 (latency < 1s, non-blocking).
#
# Strategy: start watch.sh in the background, capture its stdout to a temp
# file, write test messages to messages.log via append_message(), poll the
# captured stdout file to assert on its contents, then kill the watcher.
# Long-running watcher processes are terminated (or have already self-exited
# on sentinel) at the end of each test block.
#
# Test cases:
#   1. Argument validation — missing pair_code, nonexistent pair_code,
#      invalid start_seq all exit non-zero.
#   2. start_seq filtering — only messages with seq > start_seq are emitted
#      (pre-existing seq=1 not re-delivered when start_seq=1).
#   3. Multiple messages in order — each message produces exactly one stdout
#      line; lines appear in sequence_number order.
#   4. session_ended sentinel — produces exactly one termination line, then
#      the watcher process exits on its own (verified via wait, exit 0).
#   5. Process gone after sentinel — kill -0 fails after wait confirms reap.
#   6. Corrupted NDJSON — watcher keeps running; picks up next valid message.
#   7. Latency — from appending a message to it appearing in stdout < 1000ms,
#      confirming the 150ms poll interval is honoured.
#   8. own_role self-echo filter — when own_role is passed, messages authored
#      by that same role are not emitted, but messages from the other role
#      still are, and the sequence pointer still advances past skipped lines.
#
# NOTE: do NOT use set -e — tests must observe failure, not abort on it.

TESTS_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)" || {
    printf 'FATAL: cannot determine tests dir\n' >&2; exit 1
}
TALK_DIR="$(cd "$TESTS_DIR/.." 2>/dev/null && pwd)" || {
    printf 'FATAL: talk dir not found at %s/..\n' "$TESTS_DIR" >&2; exit 1
}
LIB_DIR="$TALK_DIR/lib"
WATCH_SH="$TALK_DIR/watch.sh"

# Load test helpers (TAP-style output)
. "$TESTS_DIR/helpers.sh"

# Isolated temp dir — avoid polluting ~/.claude/talk-sessions/
TEST_BASE_DIR="${TMPDIR:-/tmp}/talk-test-watch-$$"
mkdir -p "$TEST_BASE_DIR"
export TALK_SESSIONS_BASE="$TEST_BASE_DIR"

# Source lib files so tests can call append_message() directly.
# Guard with file-existence checks (dash exits the whole shell on missing '.').
[ -f "$LIB_DIR/errors.sh"  ] && . "$LIB_DIR/errors.sh"
[ -f "$LIB_DIR/message.sh" ] && . "$LIB_DIR/message.sh"

# Override any cleanup trap set by errors.sh — we own it now.
# Track watcher PIDs so the cleanup kills any still-running ones.
WATCHER_PIDS=""

cleanup() {
    for _pid in $WATCHER_PIDS; do
        kill "$_pid" 2>/dev/null
        wait "$_pid" 2>/dev/null
    done
    rm -rf "$TEST_BASE_DIR"
}
trap cleanup EXIT INT TERM

printf '# test_watch.sh — background watcher (FR-008, FR-011, NFR-001)\n'
printf '# WATCH_SH:          %s\n' "$WATCH_SH"
printf '# TALK_SESSIONS_BASE: %s\n' "$TEST_BASE_DIR"
printf '\n'

# ---------------------------------------------------------------------------
# Guard: watch.sh must exist before we can run any tests.
# ---------------------------------------------------------------------------
if [ ! -f "$WATCH_SH" ]; then
    printf 'not ok 0 - FATAL: %s not found — cannot run tests\n' "$WATCH_SH"
    exit 1
fi

# ---------------------------------------------------------------------------
# Local helper: assert_lt — asserts actual < limit
# ---------------------------------------------------------------------------
assert_lt() {
    local actual="$1" limit="$2" desc="${3:-value < limit}"
    TEST_NUM=$((TEST_NUM + 1))
    if [ "$actual" -lt "$limit" ]; then
        printf 'ok %d - %s (actual=%d < limit=%d)\n' "$TEST_NUM" "$desc" "$actual" "$limit"
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        printf 'not ok %d - %s (actual=%d >= limit=%d)\n' "$TEST_NUM" "$desc" "$actual" "$limit"
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
}

# assert_not_contains: assert string does NOT contain substring
assert_not_contains() {
    local haystack="$1" needle="$2" desc="${3:-string does not contain value}"
    TEST_NUM=$((TEST_NUM + 1))
    if printf '%s' "$haystack" | grep -qF "$needle"; then
        printf 'not ok %d - %s\n' "$TEST_NUM" "$desc"
        printf '#   unexpectedly found: %s\n' "$needle"
        printf '#   in string: %s\n' "$haystack"
        FAIL_COUNT=$((FAIL_COUNT + 1))
    else
        printf 'ok %d - %s\n' "$TEST_NUM" "$desc"
        PASS_COUNT=$((PASS_COUNT + 1))
    fi
}

# ---------------------------------------------------------------------------
# _ms: current time in milliseconds (best-effort; falls back to seconds*1000)
# ---------------------------------------------------------------------------
_ms() {
    python3 -c "import time; print(int(time.time() * 1000))" 2>/dev/null && return
    perl -MTime::HiRes=time -e 'printf "%.0f\n", time*1000' 2>/dev/null && return
    echo "$(($(date +%s) * 1000))"
}

# ---------------------------------------------------------------------------
# _create_session: create a minimal connected session with empty messages.log
# Usage: _create_session <pair_code>
# ---------------------------------------------------------------------------
_create_session() {
    local pc="$1"
    local dir="$TEST_BASE_DIR/$pc"
    mkdir -p "$dir"
    /usr/bin/jq -n \
        --arg pair_code    "$pc" \
        --arg created_at   "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --arg msg_log_path "$dir/messages.log" \
        '{pair_code: $pair_code, status: "connected",
          initiator: "test_initiator", peer: "test_peer",
          created_at: $created_at, message_log_path: $msg_log_path}' \
        > "$dir/session.json" 2>/dev/null
    touch "$dir/messages.log"
}

# ---------------------------------------------------------------------------
# _start_watcher: start watch.sh in the background; set WATCHER_PID global.
#
# IMPORTANT: do NOT call this via command substitution ($(...)) — that would
# create a subshell, making the watcher a grandchild of the test shell and
# causing `wait $WATCHER_PID` to fail with "not a child of this shell".
# Always call as a plain statement:
#   _start_watcher <pair_code> <start_seq> <stdout_file> [stderr_file] [own_role]
#   watcher_N="$WATCHER_PID"
# ---------------------------------------------------------------------------
WATCHER_PID=""
_start_watcher() {
    local pc="$1" ss="$2" out="$3" err="${4:-/dev/null}" role="${5:-}"
    TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$WATCH_SH" "$pc" "$ss" "$role" \
        > "$out" 2> "$err" &
    WATCHER_PID="$!"
}

# ---------------------------------------------------------------------------
# _wait_for_content: poll file until grep pattern appears or timeout (ms).
# Returns 0 if found, 1 on timeout.
# ---------------------------------------------------------------------------
_wait_for_content() {
    local file="$1" pattern="$2" timeout_ms="${3:-1000}"
    local waited=0
    while [ "$waited" -lt "$timeout_ms" ]; do
        grep -qF "$pattern" "$file" 2>/dev/null && return 0
        sleep 0.05
        waited=$((waited + 50))
    done
    return 1
}

# ---------------------------------------------------------------------------
# _wait_for_exit: poll until process exits or timeout (ms).
# Returns 0 if exited, 1 on timeout (still running).
# ---------------------------------------------------------------------------
_wait_for_exit() {
    local pid="$1" timeout_ms="${2:-2000}"
    local waited=0
    while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt "$timeout_ms" ]; do
        sleep 0.1
        waited=$((waited + 100))
    done
    kill -0 "$pid" 2>/dev/null && return 1
    return 0
}

# ---------------------------------------------------------------------------
# Test block 1: Argument validation
# ---------------------------------------------------------------------------
printf '# --- Block 1: argument validation ---\n'

# 1a. Missing pair_code → exit non-zero
out_v="$TEST_BASE_DIR/v_out.txt"
err_v="$TEST_BASE_DIR/v_err.txt"
TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$WATCH_SH" > "$out_v" 2> "$err_v"
assert_fail "$?" "missing pair_code exits non-zero"

# 1b. Nonexistent pair_code → exit non-zero, ERR_TALK_SESSION_NOT_FOUND in stderr
TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$WATCH_SH" "nosuchcode99" "0" > "$out_v" 2> "$err_v"
assert_fail "$?" "nonexistent pair_code exits non-zero"
assert_contains "$(cat "$err_v" 2>/dev/null)" "ERR_TALK_SESSION_NOT_FOUND" \
    "nonexistent pair_code: stderr contains ERR_TALK_SESSION_NOT_FOUND"

# 1c. Invalid start_seq (non-numeric) → exit non-zero
_create_session "vtinv"
TALK_SESSIONS_BASE="$TEST_BASE_DIR" sh "$WATCH_SH" "vtinv" "abc" > "$out_v" 2> "$err_v"
assert_fail "$?" "non-numeric start_seq exits non-zero"

# ---------------------------------------------------------------------------
# Test block 2: start_seq filtering — pre-existing messages must NOT be emitted
# ---------------------------------------------------------------------------
printf '# --- Block 2: start_seq filtering ---\n'

pc2="wt02"
_create_session "$pc2"

# Pre-populate seq=1 (opening message already delivered by connect.sh)
TALK_SESSIONS_BASE="$TEST_BASE_DIR" append_message "$pc2" "initiator" "Opening question" "null"

out2="$TEST_BASE_DIR/out2.txt"
err2="$TEST_BASE_DIR/err2.txt"
touch "$out2"

# Start watcher with start_seq=1 (seq=1 already delivered; watch for seq>1)
_start_watcher "$pc2" "1" "$out2" "$err2"
watcher2="$WATCHER_PID"
WATCHER_PIDS="$WATCHER_PIDS $watcher2"

# Give watcher time to start and do its initial poll
sleep 0.3

# Append seq=2 — this SHOULD be emitted
TALK_SESSIONS_BASE="$TEST_BASE_DIR" append_message "$pc2" "peer" "First reply from peer" "null"

# Wait for the message to appear (up to 1s)
_wait_for_content "$out2" "[peer] First reply from peer" 1000

out2_contents="$(cat "$out2" 2>/dev/null)"

assert_not_contains "$out2_contents" "Opening question" \
    "seq=1 is NOT emitted when start_seq=1 (already delivered)"
assert_contains "$out2_contents" "[peer] First reply from peer" \
    "seq=2 IS emitted (seq > start_seq=1)"

kill "$watcher2" 2>/dev/null
wait "$watcher2" 2>/dev/null

# ---------------------------------------------------------------------------
# Test block 3: Multiple messages in order — one stdout line per message
# ---------------------------------------------------------------------------
printf '# --- Block 3: multiple messages in order ---\n'

pc3="wt03"
_create_session "$pc3"

# Pre-populate seq=1
TALK_SESSIONS_BASE="$TEST_BASE_DIR" append_message "$pc3" "initiator" "Question" "null"

out3="$TEST_BASE_DIR/out3.txt"
err3="$TEST_BASE_DIR/err3.txt"
touch "$out3"

_start_watcher "$pc3" "1" "$out3" "$err3"
watcher3="$WATCHER_PID"
WATCHER_PIDS="$WATCHER_PIDS $watcher3"

sleep 0.3

# Append seq=2 and seq=3 in quick succession
TALK_SESSIONS_BASE="$TEST_BASE_DIR" append_message "$pc3" "peer"      "Peer message A" "null"
TALK_SESSIONS_BASE="$TEST_BASE_DIR" append_message "$pc3" "initiator" "Initiator reply" "null"

# Wait for both to appear (allow up to 1.5s for 2 poll cycles)
_wait_for_content "$out3" "[initiator] Initiator reply" 1500

out3_contents="$(cat "$out3" 2>/dev/null)"
out3_lines="$(printf '%s' "$out3_contents" | grep -c '^\[' 2>/dev/null || echo 0)"

assert_eq "$out3_lines" "2" "exactly 2 stdout lines for 2 messages (one per message)"
assert_contains "$out3_contents" "[peer] Peer message A"      "seq=2 line contains peer message"
assert_contains "$out3_contents" "[initiator] Initiator reply" "seq=3 line contains initiator message"

# Verify order: [peer] line appears before [initiator] line
peer_line_num="$(printf '%s' "$out3_contents" | grep -n '^\[peer\]' | head -1 | cut -d: -f1)"
init_line_num="$(printf '%s' "$out3_contents" | grep -n '^\[initiator\]' | head -1 | cut -d: -f1)"
peer_line_num="${peer_line_num:-0}"
init_line_num="${init_line_num:-99}"
assert_lt "$peer_line_num" "$init_line_num" \
    "seq=2 [peer] line appears before seq=3 [initiator] line (correct order)"

kill "$watcher3" 2>/dev/null
wait "$watcher3" 2>/dev/null

# ---------------------------------------------------------------------------
# Test block 4: session_ended sentinel — one termination line, process self-exits
# ---------------------------------------------------------------------------
printf '# --- Block 4: session_ended sentinel causes self-exit ---\n'

pc4="wt04"
_create_session "$pc4"

# Pre-populate seq=1
TALK_SESSIONS_BASE="$TEST_BASE_DIR" append_message "$pc4" "initiator" "Setup question" "null"

out4="$TEST_BASE_DIR/out4.txt"
err4="$TEST_BASE_DIR/err4.txt"
touch "$out4"

_start_watcher "$pc4" "1" "$out4" "$err4"
watcher4="$WATCHER_PID"
WATCHER_PIDS="$WATCHER_PIDS $watcher4"

sleep 0.3

# Append a normal message (seq=2)
TALK_SESSIONS_BASE="$TEST_BASE_DIR" append_message "$pc4" "peer" "Normal before sentinel" "null"
_wait_for_content "$out4" "[peer] Normal before sentinel" 1000

# Append the sentinel row (seq=3, type=session_ended)
TALK_SESSIONS_BASE="$TEST_BASE_DIR" append_message "$pc4" "initiator" "" "session_ended"

# Wait for watcher to self-exit (up to 2s — it needs one more poll cycle)
if _wait_for_exit "$watcher4" 2000; then
    # Watcher exited on its own — get exit code
    wait "$watcher4"
    sentinel_exit=$?
    assert_success "$sentinel_exit" "watcher exits with code 0 after sentinel"
else
    # Watcher did NOT exit — test failure
    TEST_NUM=$((TEST_NUM + 1))
    printf 'not ok %d - watcher did NOT self-exit after session_ended sentinel\n' "$TEST_NUM"
    FAIL_COUNT=$((FAIL_COUNT + 1))
    kill "$watcher4" 2>/dev/null
    wait "$watcher4" 2>/dev/null
fi

out4_contents="$(cat "$out4" 2>/dev/null)"
assert_contains "$out4_contents" "[Session Ended]" \
    "sentinel produces a [Session Ended] termination line on stdout"

# Count termination lines — must be exactly 1
term_lines="$(printf '%s' "$out4_contents" | grep -c '\[Session Ended\]' 2>/dev/null || echo 0)"
assert_eq "$term_lines" "1" "exactly one [Session Ended] line (not duplicated)"

# ---------------------------------------------------------------------------
# Test block 5: process is actually gone after sentinel (no orphan)
# ---------------------------------------------------------------------------
printf '# --- Block 5: process gone after sentinel ---\n'

# watcher4 was waited on above. Kill -0 should now fail (process is reaped).
if kill -0 "$watcher4" 2>/dev/null; then
    TEST_NUM=$((TEST_NUM + 1))
    printf 'not ok %d - watcher4 process still exists after wait (orphan)\n' "$TEST_NUM"
    FAIL_COUNT=$((FAIL_COUNT + 1))
    kill "$watcher4" 2>/dev/null
    wait "$watcher4" 2>/dev/null
else
    TEST_NUM=$((TEST_NUM + 1))
    printf 'ok %d - watcher process is gone after sentinel + wait (no orphan)\n' "$TEST_NUM"
    PASS_COUNT=$((PASS_COUNT + 1))
fi

# ---------------------------------------------------------------------------
# Test block 6: corrupted NDJSON line does not crash the watcher
# ---------------------------------------------------------------------------
printf '# --- Block 6: corrupted NDJSON line is skipped gracefully ---\n'

pc6="wt06"
_create_session "$pc6"

# Pre-populate seq=1
TALK_SESSIONS_BASE="$TEST_BASE_DIR" append_message "$pc6" "initiator" "Setup" "null"

out6="$TEST_BASE_DIR/out6.txt"
err6="$TEST_BASE_DIR/err6.txt"
touch "$out6"

_start_watcher "$pc6" "1" "$out6" "$err6"
watcher6="$WATCHER_PID"
WATCHER_PIDS="$WATCHER_PIDS $watcher6"

sleep 0.3

# Inject a corrupted non-JSON line directly (bypassing append_message)
printf 'THIS IS NOT VALID JSON AT ALL !!!\n' >> "$TEST_BASE_DIR/$pc6/messages.log"

sleep 0.4

# Watcher should still be running (not crashed by the bad line)
TEST_NUM=$((TEST_NUM + 1))
if kill -0 "$watcher6" 2>/dev/null; then
    printf 'ok %d - watcher still running after corrupted NDJSON line\n' "$TEST_NUM"
    PASS_COUNT=$((PASS_COUNT + 1))
else
    printf 'not ok %d - watcher crashed on corrupted NDJSON line\n' "$TEST_NUM"
    FAIL_COUNT=$((FAIL_COUNT + 1))
fi

# Stderr should have a warning about the bad line
err6_contents="$(cat "$err6" 2>/dev/null)"
assert_contains "$err6_contents" "warning" \
    "watcher logs a warning to stderr for the corrupted line"

# Append a valid message directly as raw JSON with seq=2.
# We bypass append_message here because it reads the last line of messages.log
# to determine the next sequence_number; the corrupted line at the tail would
# make jq fail and reset the counter to seq=1, which the watcher would skip
# (already at last_seq=1). Writing seq=2 directly is the correct test input.
/usr/bin/jq -cn \
    --arg session_id "$pc6" \
    --arg sender    "peer" \
    --arg content   "After corrupted line" \
    --arg ts        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{session_id: $session_id, sender: $sender, timestamp: $ts,
      content: $content, sequence_number: 2, type: null}' \
    >> "$TEST_BASE_DIR/$pc6/messages.log"
_wait_for_content "$out6" "[peer] After corrupted line" 1000

out6_contents="$(cat "$out6" 2>/dev/null)"
assert_contains "$out6_contents" "[peer] After corrupted line" \
    "watcher emits the valid message that follows the corrupted line"

kill "$watcher6" 2>/dev/null
wait "$watcher6" 2>/dev/null

# ---------------------------------------------------------------------------
# Test block 7: latency — from append to stdout appearance < 1000ms
# ---------------------------------------------------------------------------
printf '# --- Block 7: latency < 1000ms (NFR-001) ---\n'

pc7="wt07"
_create_session "$pc7"

# Pre-populate seq=1
TALK_SESSIONS_BASE="$TEST_BASE_DIR" append_message "$pc7" "initiator" "Latency setup" "null"

out7="$TEST_BASE_DIR/out7.txt"
err7="$TEST_BASE_DIR/err7.txt"
touch "$out7"

_start_watcher "$pc7" "1" "$out7" "$err7"
watcher7="$WATCHER_PID"
WATCHER_PIDS="$WATCHER_PIDS $watcher7"

# Give watcher time to start and settle
sleep 0.3

# Record time immediately before appending
t0=$(_ms)

# Append seq=2
TALK_SESSIONS_BASE="$TEST_BASE_DIR" append_message "$pc7" "peer" "Latency probe message" "null"

# Poll until the message appears in stdout (max 1000ms)
_wait_for_content "$out7" "[peer] Latency probe message" 1000

t1=$(_ms)
elapsed=$((t1 - t0))

assert_lt "$elapsed" "1000" "latency from append to stdout < 1000ms (NFR-001); actual: ${elapsed}ms"

kill "$watcher7" 2>/dev/null
wait "$watcher7" 2>/dev/null

# ---------------------------------------------------------------------------
# Test block 8: own_role self-echo filter
# ---------------------------------------------------------------------------
printf '# --- Block 8: own_role self-echo filter ---\n'

pc8="wt08"
_create_session "$pc8"

# Pre-populate seq=1
TALK_SESSIONS_BASE="$TEST_BASE_DIR" append_message "$pc8" "initiator" "Setup question" "null"

out8="$TEST_BASE_DIR/out8.txt"
err8="$TEST_BASE_DIR/err8.txt"
touch "$out8"

# This watcher belongs to the initiator side.
_start_watcher "$pc8" "1" "$out8" "$err8" "initiator"
watcher8="$WATCHER_PID"
WATCHER_PIDS="$WATCHER_PIDS $watcher8"

sleep 0.3

# seq=2: authored by initiator (own_role) — must NOT be emitted.
TALK_SESSIONS_BASE="$TEST_BASE_DIR" append_message "$pc8" "initiator" "My own outgoing message" "null"
# seq=3: authored by peer — must still be emitted normally.
TALK_SESSIONS_BASE="$TEST_BASE_DIR" append_message "$pc8" "peer" "Reply from peer" "null"

_wait_for_content "$out8" "[peer] Reply from peer" 1500

out8_contents="$(cat "$out8" 2>/dev/null)"

assert_not_contains "$out8_contents" "My own outgoing message" \
    "own_role=initiator: own outgoing message is NOT echoed back"
assert_contains "$out8_contents" "[peer] Reply from peer" \
    "own_role=initiator: peer's message is still emitted normally"

out8_lines="$(printf '%s' "$out8_contents" | grep -c '^\[' 2>/dev/null || echo 0)"
assert_eq "$out8_lines" "1" "own_role=initiator: exactly 1 line emitted (self-echo skipped, peer msg kept)"

kill "$watcher8" 2>/dev/null
wait "$watcher8" 2>/dev/null

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
finish_tests
