#!/usr/bin/env sh
# remote.sh — client side of agent-talk remote mode (SD §9.3, change-001).
#
# Requires: errors.sh sourced first; curl and jq on PATH (jq at $_JQ).
#
# Configuration (FR-016, FR-022). Each key is read from the environment
# first, then from a KEY=value line in $TALK_CONF (default ~/.claude/talk.conf).
# The file is parsed, never sourced.
#
#   TALK_HOST_URL                 base URL of talks-server, e.g. https://talk.example.com
#   TALK_MODE                     "local" forces /talk:new to stay local
#   TALK_SHARED_SECRET            sent as X-Talk-Secret when set
#   TALK_CF_ACCESS_CLIENT_ID      Cloudflare Access service token (optional)
#   TALK_CF_ACCESS_CLIENT_SECRET
#
# Mode selection (SD D9):
#   new      -> remote when TALK_HOST_URL is set and TALK_MODE != local
#   connect  -> remote when TALK_HOST_URL is set and the code has the remote
#               shape (16 chars); a 6-char code always stays local
#   send/end/watch -> remote when a token record exists for the code
#
# Token records live in $TALK_REMOTE_STATE_DIR (default ~/.claude/talk-remote),
# one file per pair code, mode 600 (FR-018).
#
# Secrets (role token, shared secret, CF Access secret) are passed to curl
# through a mode-600 header file, never on the command line, so they do not
# show up in the process list.

if [ -n "${_REMOTE_SH_LOADED:-}" ]; then
    return 0
fi
_REMOTE_SH_LOADED=1

_JQ="${_JQ:-$(command -v jq 2>/dev/null || printf /usr/bin/jq)}"

ERR_TALK_FORBIDDEN="ERR_TALK_FORBIDDEN"
ERR_TALK_RATE_LIMITED="ERR_TALK_RATE_LIMITED"
ERR_TALK_REMOTE_UNAVAILABLE="ERR_TALK_REMOTE_UNAVAILABLE"
ERR_TALK_MESSAGE_TOO_LARGE="ERR_TALK_MESSAGE_TOO_LARGE"

TALK_REMOTE_CODE_LENGTH=16
TALK_REMOTE_CODE_CHARSET="abcdefghjkmnpqrstuvwxyz23456789"

# ---------------------------------------------------------------------------
# talk_conf_get <KEY>: print the configured value (env wins over file).
# ---------------------------------------------------------------------------
talk_conf_get() {
    local key="$1"
    local val
    eval "val=\"\${$key:-}\""
    if [ -n "$val" ]; then
        printf '%s' "$val"
        return 0
    fi
    local conf="${TALK_CONF:-$HOME/.claude/talk.conf}"
    [ -f "$conf" ] || return 0
    # Last matching "KEY=value" line wins; strip optional surrounding quotes.
    sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*//p" "$conf" 2>/dev/null \
        | tail -n 1 \
        | sed -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"
}

# talk_remote_host: configured host URL without trailing slash (may be empty).
talk_remote_host() {
    talk_conf_get TALK_HOST_URL | sed 's:/*$::'
}

# talk_remote_wanted_for_new: 0 if /talk:new should create a remote session.
talk_remote_wanted_for_new() {
    [ -n "$(talk_remote_host)" ] || return 1
    [ "$(talk_conf_get TALK_MODE)" = "local" ] && return 1
    return 0
}

# talk_is_remote_code <code>: 0 if the code has the remote shape.
talk_is_remote_code() {
    local code="$1"
    [ "${#code}" -eq "$TALK_REMOTE_CODE_LENGTH" ] || return 1
    case "$code" in
        *[!abcdefghjkmnpqrstuvwxyz23456789]*) return 1 ;;
    esac
    return 0
}

talk_remote_state_dir() {
    printf '%s' "${TALK_REMOTE_STATE_DIR:-$HOME/.claude/talk-remote}"
}

talk_remote_record_path() {
    printf '%s/%s.json' "$(talk_remote_state_dir)" "$1"
}

# talk_remote_has_record <code>: 0 if this machine holds a token for <code>.
talk_remote_has_record() {
    talk_is_remote_code "$1" || return 1
    [ -f "$(talk_remote_record_path "$1")" ]
}

# talk_remote_save_record <code> <host> <role> <token>
talk_remote_save_record() {
    local code="$1" host="$2" role="$3" token="$4"
    local dir
    dir="$(talk_remote_state_dir)"
    (umask 077 && mkdir -p "$dir") || return 1
    local dest tmp
    dest="$(talk_remote_record_path "$code")"
    tmp="${dest}.tmp.$$"
    (
        umask 077
        "$_JQ" -n --arg pair_code "$code" --arg host "$host" \
            --arg role "$role" --arg token "$token" \
            '{pair_code: $pair_code, host: $host, role: $role, token: $token}' > "$tmp"
    ) || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$dest"
}

# talk_remote_load_record <code>: sets TR_HOST, TR_ROLE, TR_TOKEN.
talk_remote_load_record() {
    local path
    path="$(talk_remote_record_path "$1")"
    TR_HOST="$("$_JQ" -r '.host // empty' "$path" 2>/dev/null)"
    TR_ROLE="$("$_JQ" -r '.role // empty' "$path" 2>/dev/null)"
    TR_TOKEN="$("$_JQ" -r '.token // empty' "$path" 2>/dev/null)"
    [ -n "$TR_HOST" ] && [ -n "$TR_ROLE" ] && [ -n "$TR_TOKEN" ]
}

# ---------------------------------------------------------------------------
# talk_remote_call <method> <url> [<json_body>] [<bearer_token>] [<max_time>]
#
# Sets:
#   TR_STATUS — HTTP status ("000" when the request never completed)
#   TR_BODY   — response body
# Returns curl's exit status.
# ---------------------------------------------------------------------------
talk_remote_call() {
    local method="$1" url="$2" body="${3:-}" token="${4:-}" max_time="${5:-20}"
    local hdr out rc secret cf_id cf_secret
    hdr="$(umask 077 && mktemp "${TMPDIR:-/tmp}/talk_hdr_XXXXXX")" || return 1
    out="$(mktemp "${TMPDIR:-/tmp}/talk_out_XXXXXX")" || { rm -f "$hdr"; return 1; }

    {
        printf 'Content-Type: application/json\n'
        printf 'Accept: application/json\n'
        [ -n "$token" ] && printf 'Authorization: Bearer %s\n' "$token"
        secret="$(talk_conf_get TALK_SHARED_SECRET)"
        [ -n "$secret" ] && printf 'X-Talk-Secret: %s\n' "$secret"
        cf_id="$(talk_conf_get TALK_CF_ACCESS_CLIENT_ID)"
        cf_secret="$(talk_conf_get TALK_CF_ACCESS_CLIENT_SECRET)"
        if [ -n "$cf_id" ] && [ -n "$cf_secret" ]; then
            printf 'CF-Access-Client-Id: %s\n' "$cf_id"
            printf 'CF-Access-Client-Secret: %s\n' "$cf_secret"
        fi
    } > "$hdr"

    if [ -n "$body" ]; then
        TR_STATUS="$(printf '%s' "$body" | curl -sS -o "$out" -w '%{http_code}' \
            -X "$method" -H "@$hdr" --connect-timeout 10 --max-time "$max_time" \
            --data-binary @- "$url" 2>/dev/null)"
        rc=$?
    else
        TR_STATUS="$(curl -sS -o "$out" -w '%{http_code}' \
            -X "$method" -H "@$hdr" --connect-timeout 10 --max-time "$max_time" \
            "$url" 2>/dev/null)"
        rc=$?
    fi
    TR_BODY="$(cat "$out" 2>/dev/null)"
    rm -f "$hdr" "$out"
    [ -n "$TR_STATUS" ] || TR_STATUS="000"
    return "$rc"
}

# ---------------------------------------------------------------------------
# talk_remote_fail <host>: map the last failed response to talk_fail (exits).
# Domain errors carry {"error": {"code", "message"}}; anything else is
# ERR_TALK_REMOTE_UNAVAILABLE (FR-023).
# ---------------------------------------------------------------------------
talk_remote_fail() {
    local host="$1" code msg
    case "$TR_STATUS" in
        000|5??)
            talk_fail "$ERR_TALK_REMOTE_UNAVAILABLE" \
                "Không kết nối được talks-server tại '${host}'. Kiểm tra TALK_HOST_URL và tunnel."
            ;;
    esac
    code="$(printf '%s' "$TR_BODY" | "$_JQ" -r '.error.code // empty' 2>/dev/null)"
    msg="$(printf '%s' "$TR_BODY" | "$_JQ" -r '.error.message // empty' 2>/dev/null)"
    case "$code" in
        ERR_TALK_*)
            talk_fail "$code" "$msg"
            ;;
    esac
    talk_fail "$ERR_TALK_REMOTE_UNAVAILABLE" \
        "Không kết nối được talks-server tại '${host}' (HTTP ${TR_STATUS}, response không hợp lệ). Kiểm tra TALK_HOST_URL và tunnel."
}

# talk_json_str <text>: encode text as a JSON string.
talk_json_str() {
    printf '%s' "$1" | "$_JQ" -Rs '.'
}
