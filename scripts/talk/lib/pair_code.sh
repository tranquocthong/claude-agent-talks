#!/usr/bin/env sh
# pair_code.sh — Random pair code generation with collision detection.
#
# Requires: errors.sh must be sourced before this file.
#
# Provides:
#   generate_pair_code()
#       Generate a unique 6-character pair code drawn from a reduced lowercase
#       alphanumeric charset that excludes visually similar characters.
#       Uses /dev/urandom for randomness.
#       Scans $TALK_SESSIONS_BASE for existing <pair_code> directories to
#       detect collisions. Retries up to 10 times; fails with a non-zero exit
#       and a clear stderr message if all candidates collide.
#       Prints the generated code to stdout on success.
#       Returns 0 on success, 1 on failure.
#       Honors $TALK_SESSIONS_BASE env var (default: ~/.claude/talk-sessions).
#
# Charset: abcdefghjkmnpqrstuvwxyz23456789 (31 characters)
#   - All lowercase letters except i (confused with 1/l), l (confused with 1/i),
#     o (confused with 0)
#   - Digits 2-9 only; 0 (confused with o) and 1 (confused with i/l) excluded
# Length: fixed at 6 characters → 31^6 ≈ 887 million possible codes.
#
# All identifiers, comments, and messages are in English (project convention).

# Guard against double-sourcing
if [ -n "${_PAIR_CODE_SH_LOADED:-}" ]; then
    return 0
fi
_PAIR_CODE_SH_LOADED=1

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

# Charset: 31 visually distinct lowercase alphanumeric characters.
_PAIR_CODE_CHARSET="abcdefghjkmnpqrstuvwxyz23456789"

# Number of characters in _PAIR_CODE_CHARSET (must stay in sync).
_PAIR_CODE_CHARSET_SIZE=31

# Fixed code length. 31^6 = 887,503,681 possible codes — far more than needed
# for local pair sessions; collision probability stays negligible in practice.
_PAIR_CODE_LENGTH=6

# ---------------------------------------------------------------------------
# _pair_code_generate_one: Generate one candidate pair code via /dev/urandom.
#
# Reads _PAIR_CODE_LENGTH random bytes from /dev/urandom as unsigned decimal
# integers, then maps each byte to a charset character via modulo. With
# charset size 31 and byte range 0-255: 256 = 31*8 + 8, so bytes 248-255 have
# a tiny extra weight on the first 8 characters — negligible for pair codes.
#
# Outputs the code (no trailing newline) to stdout. Returns 0 on success, 1
# on error (e.g. /dev/urandom unreadable).
#
# NOTE: Tests may override this function to inject known outputs, enabling
# deterministic collision and exhaustion testing without touching /dev/urandom.
# ---------------------------------------------------------------------------
_pair_code_generate_one() {
    local charset="$_PAIR_CODE_CHARSET"
    local length="$_PAIR_CODE_LENGTH"
    local charset_size="$_PAIR_CODE_CHARSET_SIZE"

    # Read 'length' random bytes from /dev/urandom as unsigned decimal integers.
    # od output example: "          59 251  47 172  52 206" — shell word splitting
    # on the unquoted variable handles any leading/trailing whitespace correctly.
    local bytes
    bytes="$(od -An -tu1 -N"$length" /dev/urandom 2>/dev/null)"
    if [ -z "$bytes" ]; then
        printf '_pair_code_generate_one: failed to read %d bytes from /dev/urandom\n' \
            "$length" >&2
        return 1
    fi

    # Map each byte to a charset character via modulo.
    local code=""
    for byte in $bytes; do
        local idx=$((byte % charset_size))
        # cut -c uses 1-based indexing; idx is 0-based, so add 1.
        local char
        char="$(printf '%s' "$charset" | cut -c$((idx + 1)))"
        code="${code}${char}"
    done

    printf '%s\n' "$code"
}

# ---------------------------------------------------------------------------
# generate_pair_code: Generate a unique pair code with collision detection.
#
# Scans $TALK_SESSIONS_BASE for existing <pair_code> directories (test -d).
# Retries up to 10 attempts on collision.
# On exhaustion (all attempts collide), prints a clear operational error to
# stderr and returns 1. This is an unexpected internal failure — callers
# should propagate the error to the user.
#
# Usage: generate_pair_code
# Output: prints the pair code to stdout on success.
# Returns: 0 on success, 1 on failure.
# ---------------------------------------------------------------------------
generate_pair_code() {
    local sessions_base="${TALK_SESSIONS_BASE:-$HOME/.claude/talk-sessions}"
    local max_attempts=10
    local attempt=0

    while [ "$attempt" -lt "$max_attempts" ]; do
        attempt=$((attempt + 1))

        # Generate a candidate code.
        local candidate
        candidate="$(_pair_code_generate_one 2>/dev/null)"
        if [ $? -ne 0 ] || [ -z "$candidate" ]; then
            printf 'generate_pair_code: RNG error on attempt %d, retrying\n' \
                "$attempt" >&2
            continue
        fi

        # Collision check: a directory with this code already means an active
        # or abandoned session exists — skip and retry.
        if test -d "${sessions_base}/${candidate}"; then
            continue
        fi

        printf '%s\n' "$candidate"
        return 0
    done

    # Exhausted all retry attempts — every candidate collided with an existing
    # session directory. This is an operational/internal error, not a user error.
    printf 'generate_pair_code: exhausted all %d attempts; each candidate code collided with an existing session directory under %s. Manual cleanup of stale sessions may be needed.\n' \
        "$max_attempts" \
        "$sessions_base" >&2
    return 1
}
