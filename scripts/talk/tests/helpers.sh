#!/usr/bin/env sh
# Test helper functions for agent-talk tests.
# Produces TAP-style output. Source this file before running tests.
#
# Usage:
#   . "$(dirname "$0")/helpers.sh"
#   assert_eq "$actual" "$expected" "description"
#   finish_tests

# Isolate every suite from the developer's own remote-mode configuration
# (change-001): without this, a ~/.claude/talk.conf with TALK_HOST_URL would
# send local-mode tests to a real talks-server.
unset TALK_HOST_URL TALK_MODE TALK_SHARED_SECRET TALK_CF_ACCESS_CLIENT_ID TALK_CF_ACCESS_CLIENT_SECRET
TALK_CONF="${TALK_TEST_CONF:-/nonexistent/talk.conf}"
TALK_REMOTE_STATE_DIR="${TALK_TEST_REMOTE_STATE_DIR:-/nonexistent/talk-remote}"
export TALK_CONF TALK_REMOTE_STATE_DIR

_JQ="${_JQ:-$(command -v jq 2>/dev/null || printf /usr/bin/jq)}"
export _JQ

PASS_COUNT=0
FAIL_COUNT=0
TEST_NUM=0

# assert_eq: check actual == expected
# Usage: assert_eq <actual> <expected> <description>
assert_eq() {
    local actual="$1"
    local expected="$2"
    local desc="${3:-assertion}"
    TEST_NUM=$((TEST_NUM + 1))
    if [ "$actual" = "$expected" ]; then
        printf 'ok %d - %s\n' "$TEST_NUM" "$desc"
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        printf 'not ok %d - %s\n' "$TEST_NUM" "$desc"
        printf '#   expected: %s\n' "$expected"
        printf '#   actual:   %s\n' "$actual"
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
}

# assert_success: check exit code is 0
# Usage: assert_success <exit_code> <description>
assert_success() {
    local exit_code="$1"
    local desc="${2:-command succeeded}"
    assert_eq "$exit_code" "0" "$desc"
}

# assert_fail: check exit code is non-zero
# Usage: assert_fail <exit_code> <description>
assert_fail() {
    local exit_code="$1"
    local desc="${2:-command exited non-zero}"
    TEST_NUM=$((TEST_NUM + 1))
    if [ "$exit_code" -ne 0 ]; then
        printf 'ok %d - %s\n' "$TEST_NUM" "$desc"
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        printf 'not ok %d - %s (expected non-zero, got 0)\n' "$TEST_NUM" "$desc"
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
}

# assert_file_exists: check file exists
# Usage: assert_file_exists <path> <description>
assert_file_exists() {
    local path="$1"
    local desc="${2:-file exists}"
    TEST_NUM=$((TEST_NUM + 1))
    if [ -f "$path" ]; then
        printf 'ok %d - %s\n' "$TEST_NUM" "$desc"
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        printf 'not ok %d - %s\n' "$TEST_NUM" "$desc"
        printf '#   file not found: %s\n' "$path"
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
}

# assert_dir_exists: check directory exists
# Usage: assert_dir_exists <path> <description>
assert_dir_exists() {
    local path="$1"
    local desc="${2:-directory exists}"
    TEST_NUM=$((TEST_NUM + 1))
    if [ -d "$path" ]; then
        printf 'ok %d - %s\n' "$TEST_NUM" "$desc"
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        printf 'not ok %d - %s\n' "$TEST_NUM" "$desc"
        printf '#   directory not found: %s\n' "$path"
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
}

# assert_dir_writable: check directory is writable
# Usage: assert_dir_writable <path> <description>
assert_dir_writable() {
    local path="$1"
    local desc="${2:-directory is writable}"
    TEST_NUM=$((TEST_NUM + 1))
    if [ -d "$path" ] && [ -w "$path" ]; then
        printf 'ok %d - %s\n' "$TEST_NUM" "$desc"
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        printf 'not ok %d - %s\n' "$TEST_NUM" "$desc"
        printf '#   path: %s\n' "$path"
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
}

# assert_contains: check string contains substring
# Usage: assert_contains <haystack> <needle> <description>
assert_contains() {
    local haystack="$1"
    local needle="$2"
    local desc="${3:-string contains expected value}"
    TEST_NUM=$((TEST_NUM + 1))
    if printf '%s' "$haystack" | grep -qF "$needle"; then
        printf 'ok %d - %s\n' "$TEST_NUM" "$desc"
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        printf 'not ok %d - %s\n' "$TEST_NUM" "$desc"
        printf '#   looking for: %s\n' "$needle"
        printf '#   in string:   %s\n' "$haystack"
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
}

# assert_json_field: extract a field via jq and assert its value
# Usage: assert_json_field <json_string> <jq_expr> <expected_raw_value> <description>
assert_json_field() {
    local json="$1"
    local jq_expr="$2"
    local expected="$3"
    local desc="${4:-JSON field check}"
    local actual
    actual="$(printf '%s' "$json" | "$_JQ" -r "$jq_expr" 2>/dev/null)"
    assert_eq "$actual" "$expected" "$desc"
}

# finish_tests: print summary line and exit with appropriate code
finish_tests() {
    printf '\n# Results: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
    if [ "$FAIL_COUNT" -gt 0 ]; then
        exit 1
    fi
    exit 0
}
