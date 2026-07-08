#!/usr/bin/env sh
# tests/test_bug_001.sh — Regression test for bug-001.
#
# bug-001: append_message() (lib/message.sh) reads the last line's
# sequence_number, increments it, then appends — as separate steps with no
# lock around the read+increment portion. Under GENUINE concurrent writes
# (multiple processes calling send.sh/append_message at the same time),
# several processes can read the same "last seq" before any of them writes,
# so they compute and write the same "next seq" — duplicate sequence_number
# values across different lines.
#
# This differs from test_stress.sh's Section 2 (rapid message burst), which
# is SEQUENTIAL (one send.sh call after another) and does not exercise this
# race — it never caught this bug. This test uses genuine parallel `&` writes
# with NO stagger, matching the live repro that discovered the bug.
#
# NOTE: do NOT use set -e — tests must observe failures, not abort on them.

TESTS_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)" || {
    printf 'FATAL: cannot determine tests dir\n' >&2; exit 1
}
TALK_DIR="$(cd "$TESTS_DIR/.." 2>/dev/null && pwd)" || {
    printf 'FATAL: talk dir not found at %s/..\n' "$TESTS_DIR" >&2; exit 1
}
NEW_SH="$TALK_DIR/new.sh"
SEND_SH="$TALK_DIR/send.sh"

. "$TESTS_DIR/helpers.sh"

# ---------------------------------------------------------------------------
# Isolated temp directory — never pollute ~/.claude/
# ---------------------------------------------------------------------------
TEST_BASE_DIR="${TMPDIR:-/tmp}/talk-test-bug001-$$"
mkdir -p "$TEST_BASE_DIR"
export TALK_SESSIONS_BASE="$TEST_BASE_DIR"

cleanup() {
    rm -rf "$TEST_BASE_DIR"
}
trap cleanup EXIT INT TERM

for _script in "$NEW_SH" "$SEND_SH"; do
    if [ ! -f "$_script" ]; then
        printf 'not ok 0 - FATAL: %s not found — cannot run bug-001 regression test\n' "$_script" >&2
        exit 1
    fi
done

echo "# test_bug_001.sh — regression: duplicate sequence_number under concurrent writes"

# ---------------------------------------------------------------------------
# Repro: create a session, then fire 20 genuinely concurrent send.sh calls
# (no stagger — matches the live repro that discovered the bug).
# ---------------------------------------------------------------------------
sh "$NEW_SH" "bug-001 repro session" >/dev/null 2>&1

PAIR_CODE="$(find "$TEST_BASE_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | head -1 | xargs basename 2>/dev/null)"
if [ -z "$PAIR_CODE" ]; then
    printf 'not ok 0 - FATAL: could not create repro session\n' >&2
    exit 1
fi

MESSAGES_LOG="$TEST_BASE_DIR/$PAIR_CODE/messages.log"
CONCURRENCY=20

i=1
while [ "$i" -le "$CONCURRENCY" ]; do
    sh "$SEND_SH" "$PAIR_CODE" "concurrent-msg-$i" >/dev/null 2>&1 &
    i=$((i + 1))
done
wait

EXPECTED_LINES=$((CONCURRENCY + 1))
ACTUAL_LINES="$(wc -l < "$MESSAGES_LOG" | tr -d ' ')"
assert_eq "$ACTUAL_LINES" "$EXPECTED_LINES" \
    "bug-001: no messages lost — messages.log has $EXPECTED_LINES lines"

# All lines must still be valid JSON (byte-level atomic append must hold
# regardless of the sequence-number race — this should always pass; if it
# ever fails, that's a more severe corruption bug, not bug-001 itself).
_invalid_json=0
while IFS= read -r _line; do
    printf '%s' "$_line" | /usr/bin/jq -e . >/dev/null 2>&1 || _invalid_json=$((_invalid_json + 1))
done < "$MESSAGES_LOG"
assert_eq "$_invalid_json" "0" \
    "bug-001: all lines remain valid JSON (no byte-level corruption)"

# The actual bug: sequence_number must be unique across all lines.
_dup_count="$(/usr/bin/jq -r '.sequence_number' "$MESSAGES_LOG" 2>/dev/null | sort -n | uniq -d | wc -l | tr -d ' ')"
assert_eq "$_dup_count" "0" \
    "bug-001: no duplicate sequence_number values under concurrent writes"

# And they must be contiguous 1..N (no gaps either — a stronger check than
# uniqueness alone; a correct fix should produce a clean 1..21 sequence).
_seq_sorted="$(/usr/bin/jq -r '.sequence_number' "$MESSAGES_LOG" 2>/dev/null | sort -n | tr '\n' ',' | sed 's/,$//')"
_expected_sorted="$(i=1; s=""; while [ "$i" -le "$EXPECTED_LINES" ]; do s="${s}${i},"; i=$((i + 1)); done; printf '%s' "$s" | sed 's/,$//')"
assert_eq "$_seq_sorted" "$_expected_sorted" \
    "bug-001: sequence numbers are contiguous 1..$EXPECTED_LINES with no gaps or duplicates"

finish_tests
