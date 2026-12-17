#!/usr/bin/env sh
# errors.sh — Centralized error handling for agent-talk scripts.
#
# Provides:
#   - ERR_TALK_* error code constants
#   - talk_fail(): print error to stderr and exit 1
#   - retry_on_failure(): retry a command up to 3 times with exponential backoff
#   - _talk_exit_cleanup(): remove stale *.tmp.* files from TALK_SESSIONS_BASE
#   - Automatic EXIT/INT/TERM trap that calls _talk_exit_cleanup
#
# Usage:
#   . /path/to/errors.sh
#   talk_fail "ERR_TALK_MISSING_QUESTION" "Please provide a question."
#
# All identifiers, comments, and messages are in English (project convention).

# Guard against double-sourcing
if [ -n "${_ERRORS_SH_LOADED:-}" ]; then
    return 0
fi
_ERRORS_SH_LOADED=1

# jq location: resolved from PATH (override with $_JQ). Hardcoding
# /usr/bin/jq broke every script on machines that install jq elsewhere
# (e.g. ~/.local/bin) — which matters once agents run on different nodes.
_JQ="${_JQ:-$(command -v jq 2>/dev/null || printf /usr/bin/jq)}"

# ---------------------------------------------------------------------------
# Error code constants (exit/status semantics: 0=success, 1=user error)
# ---------------------------------------------------------------------------
ERR_TALK_MISSING_QUESTION="ERR_TALK_MISSING_QUESTION"
ERR_TALK_SESSION_NOT_FOUND="ERR_TALK_SESSION_NOT_FOUND"
ERR_TALK_SESSION_FULL="ERR_TALK_SESSION_FULL"
ERR_TALK_SESSION_ENDED="ERR_TALK_SESSION_ENDED"

# ---------------------------------------------------------------------------
# talk_fail: print a structured error to stderr and exit 1.
#
# Usage: talk_fail <error_code> <human_readable_message>
#
# Example:
#   talk_fail "$ERR_TALK_MISSING_QUESTION" \
#     "A starting question is required. Example: /talk:new Review function X."
# ---------------------------------------------------------------------------
talk_fail() {
    local code="${1:-ERR_TALK_UNKNOWN}"
    local msg="${2:-An unknown error occurred.}"
    printf '[%s] %s\n' "$code" "$msg" >&2
    exit 1
}

# ---------------------------------------------------------------------------
# retry_on_failure: execute a command up to 3 times with exponential backoff.
#
# Backoff schedule: 1 s → 2 s → 4 s (i.e. sleep before attempt 2 and 3).
# Returns 0 on first success; returns 1 if all attempts fail.
#
# Usage: retry_on_failure <command> [args...]
#
# Example:
#   retry_on_failure mv -f "$tmp" "$dest"
# ---------------------------------------------------------------------------
retry_on_failure() {
    local max_attempts=3
    local attempt=1
    local backoff=1

    while [ "$attempt" -le "$max_attempts" ]; do
        if "$@"; then
            return 0
        fi
        if [ "$attempt" -lt "$max_attempts" ]; then
            printf 'retry_on_failure: attempt %d failed, retrying in %ds...\n' \
                "$attempt" "$backoff" >&2
            sleep "$backoff"
            backoff=$((backoff * 2))
        fi
        attempt=$((attempt + 1))
    done

    printf 'retry_on_failure: all %d attempts failed for: %s\n' \
        "$max_attempts" "$*" >&2
    return 1
}

# ---------------------------------------------------------------------------
# _talk_exit_cleanup: remove stale *.tmp.* files older than 60 minutes from
# TALK_SESSIONS_BASE. Called by the EXIT/INT/TERM trap below.
# ---------------------------------------------------------------------------
_talk_exit_cleanup() {
    if [ -n "${TALK_SESSIONS_BASE:-}" ] && [ -d "$TALK_SESSIONS_BASE" ]; then
        find "$TALK_SESSIONS_BASE" -name "*.tmp.*" -mmin +60 -delete 2>/dev/null || true
    fi
}

# Install cleanup trap. Callers that need different EXIT behavior (e.g. test
# scripts) should re-set trap AFTER sourcing this file.
trap '_talk_exit_cleanup' EXIT INT TERM
