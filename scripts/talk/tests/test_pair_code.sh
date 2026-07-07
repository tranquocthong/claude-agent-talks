#!/usr/bin/env sh
# Tests for scripts/talk/lib/pair_code.sh
#
# Covers:
#   - generate_pair_code: returns a code of exactly 6 characters
#   - charset: no forbidden chars (i/l/o/0/1) across 50 generated codes
#   - uniqueness: 200 generated codes contain no duplicates (distribution sanity)
#   - collision detection: pre-existing session dir forces a retry; next candidate used
#   - exhaustion: 10 consecutive collisions returns non-zero exit + stderr message
#
# NOTE: do NOT use set -e — tests must observe failure, not abort on it.

TESTS_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd)" || {
    printf 'FATAL: cannot determine tests dir\n' >&2; exit 1
}
LIB_DIR="$(cd "$TESTS_DIR/../lib" 2>/dev/null && pwd)" || {
    printf 'FATAL: lib dir not found at %s/../lib\n' "$TESTS_DIR" >&2; exit 1
}

# Load test helpers
. "$TESTS_DIR/helpers.sh"

# Use an isolated temp dir as sessions base to avoid polluting ~/.claude/
TEST_BASE_DIR="${TMPDIR:-/tmp}/talk-test-pair-code-$$"
mkdir -p "$TEST_BASE_DIR"
export TALK_SESSIONS_BASE="$TEST_BASE_DIR"
export TALK_LIB_DIR="$LIB_DIR"

# Source libs only if they exist.
# sh on macOS exits the entire shell on `. nonexistent_file`, so guard with
# a file-existence check. When pair_code.sh is absent, generate_pair_code is
# undefined and all assertions below will fail → RED phase confirmed.
[ -f "$LIB_DIR/errors.sh" ]    && . "$LIB_DIR/errors.sh"
[ -f "$LIB_DIR/pair_code.sh" ] && . "$LIB_DIR/pair_code.sh"

# Set our own cleanup trap AFTER sourcing libs so it wins over any trap errors.sh registers.
cleanup() {
    rm -rf "$TEST_BASE_DIR"
}
trap cleanup EXIT INT TERM

printf '# test_pair_code.sh — pair code generation + collision detection\n'
printf '# LIB_DIR: %s\n' "$LIB_DIR"
printf '# TALK_SESSIONS_BASE: %s\n' "$TEST_BASE_DIR"
printf '\n'

# ---------------------------------------------------------------------------
# Group: length
# generate_pair_code must output exactly 6 characters.
# RED: when pair_code.sh does not exist, generate_pair_code is undefined,
# the subshell returns empty, len=0 != 6 → test fails.
# ---------------------------------------------------------------------------
printf '# --- code length ---\n'

code1=""
code1="$(generate_pair_code 2>/dev/null)" || true
code1_len="$(printf '%s' "$code1" | wc -c | tr -d ' \t')"
assert_eq "$code1_len" "6" "generate_pair_code returns exactly 6 characters"

# ---------------------------------------------------------------------------
# Group: charset — no forbidden characters across 50 generated codes
# Forbidden: i (confused with 1/l), l (confused with 1/i), o (confused with 0),
#            0 (digit zero, confused with o), 1 (digit one, confused with i/l)
# ---------------------------------------------------------------------------
printf '\n# --- charset validity ---\n'

bad_charset=0
bad_char_example=""
i=0
while [ "$i" -lt 50 ]; do
    c="$(generate_pair_code 2>/dev/null)"
    case "$c" in
        *[ilo01]*)
            bad_charset=1
            bad_char_example="$c"
            break
            ;;
    esac
    i=$((i + 1))
done
assert_eq "$bad_charset" "0" \
    "no forbidden chars (i/l/o/0/1) found across 50 generated codes"
if [ "$bad_charset" -ne 0 ]; then
    printf '#   offending code: %s\n' "$bad_char_example"
fi

# ---------------------------------------------------------------------------
# Group: uniqueness across 200 generated codes (distribution sanity check)
# Probability of any collision at this scale is negligible (31^6 ~= 887M codes).
# ---------------------------------------------------------------------------
printf '\n# --- uniqueness across 200 codes ---\n'

uniq_file="${TMPDIR:-/tmp}/pair-code-uniq-$$"
i=0
while [ "$i" -lt 200 ]; do
    generate_pair_code 2>/dev/null >> "$uniq_file"
    i=$((i + 1))
done

total_codes="$(wc -l < "$uniq_file" 2>/dev/null | tr -d ' \t')"
unique_codes="$(sort -u "$uniq_file" | wc -l | tr -d ' \t')"
rm -f "$uniq_file"

assert_eq "$total_codes" "200" "generate_pair_code ran 200 times without fatal error"
assert_eq "$unique_codes" "$total_codes" "all 200 generated codes are unique"

# ---------------------------------------------------------------------------
# Group: collision detection — retry on collision, succeed on next attempt
#
# Strategy: override _pair_code_generate_one() (the internal RNG helper) to
# return a known collision code on the first call, then a collision-free code
# on subsequent calls.
#
# Important: generate_pair_code calls _pair_code_generate_one via $(...),
# creating a new subshell each time. Shell variable mutations inside a
# subshell do not propagate back to the caller. A file-based counter is used
# instead so state persists across subshell invocations.
# ---------------------------------------------------------------------------
printf '\n# --- collision detection + retry ---\n'

mkdir -p "$TEST_BASE_DIR/abcdef"   # Pre-create a session directory as collision target

_MOCK_RETRY_COUNTER="${TMPDIR:-/tmp}/pair-code-retry-cnt-$$"
printf '0\n' > "$_MOCK_RETRY_COUNTER"

_pair_code_generate_one() {
    _cnt="$(cat "$_MOCK_RETRY_COUNTER" 2>/dev/null || printf '0')"
    _cnt=$((_cnt + 1))
    printf '%d\n' "$_cnt" > "$_MOCK_RETRY_COUNTER"
    if [ "$_cnt" -eq 1 ]; then
        # First call: returns the collision code — generate_pair_code must retry.
        printf 'abcdef\n'
    else
        # Second call: returns a collision-free code — generate_pair_code succeeds.
        printf 'ghj234\n'
    fi
}

retry_exit=0
code_retry=""
code_retry="$(generate_pair_code 2>/dev/null)" || retry_exit=$?
rm -f "$_MOCK_RETRY_COUNTER"

assert_success "$retry_exit" "generate_pair_code returns 0 after collision + retry"
assert_eq "$code_retry" "ghj234" "returns the non-colliding code after retrying past collision"

# ---------------------------------------------------------------------------
# Group: exhaustion — 10 consecutive collisions → non-zero exit + stderr
#
# Strategy: override _pair_code_generate_one() to always return the same code,
# which always collides because the matching directory pre-exists.
# generate_pair_code must exhaust all 10 attempts and return non-zero exit.
# stderr is captured via a temp file (the only reliable cross-platform approach
# that avoids shell redirect ordering ambiguities in $() contexts).
# ---------------------------------------------------------------------------
printf '\n# --- exhaustion after 10 collisions ---\n'

mkdir -p "$TEST_BASE_DIR/xxxxxx"   # Pre-create the always-colliding directory

_pair_code_generate_one() {
    printf 'xxxxxx\n'
}

_exhaust_stderr_file="${TMPDIR:-/tmp}/pair-code-exhaust-stderr-$$"
exhaust_exit=0
generate_pair_code >"$_exhaust_stderr_file.stdout" 2>"$_exhaust_stderr_file" || exhaust_exit=$?
exhaust_stderr="$(cat "$_exhaust_stderr_file" 2>/dev/null)"
rm -f "$_exhaust_stderr_file" "$_exhaust_stderr_file.stdout"

assert_fail "$exhaust_exit" \
    "generate_pair_code returns non-zero after 10 consecutive collisions"
assert_contains "$exhaust_stderr" "exhaust" \
    "exhaustion stderr message mentions exhaustion"

# ---------------------------------------------------------------------------
finish_tests
