#!/usr/bin/env sh
# Tests for agent-talk remote mode (change-001, SD §9.3, TC-010..TC-017).
#
# Spins up talks-server (server/talks_server.py) on a free local port with a
# throwaway data dir, then drives the real new/connect/send/end/watch scripts
# as two "machines": side A and side B each get their own token-record dir
# and local sessions dir, so nothing is shared except the server.
#
# Requires: python3, curl, jq.

TESTS_DIR="$(cd "$(dirname "$0")" && pwd)"
TALK_DIR="$(cd "$TESTS_DIR/.." && pwd)"
REPO_DIR="$(cd "$TALK_DIR/../.." && pwd)"
SERVER_PY="$REPO_DIR/server/talks_server.py"

. "$TESTS_DIR/helpers.sh"

for bin in python3 curl; do
    if ! command -v "$bin" > /dev/null 2>&1; then
        printf '1..0 # SKIP %s not installed\n' "$bin"
        exit 0
    fi
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/talk-remote-test-XXXXXX")"
SERVER_PIDS=""

cleanup() {
    for pid in $SERVER_PIDS; do kill "$pid" 2>/dev/null; done
    wait 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

# start_server <name> [ENV=VALUE ...] — prints base URL; data in $WORK/<name>
start_server() {
    local name="$1"
    shift
    local port_file="$WORK/$name.port"
    rm -f "$port_file"
    env TALK_DATA_DIR="$WORK/$name-data" TALK_BIND=127.0.0.1 TALK_PORT=0 \
        TALK_PORT_FILE="$port_file" TALK_RETENTION_DAYS=0 \
        TALK_RATE_LIMIT_PER_MIN=10000 TALK_FAIL_LIMIT=10000 "$@" \
        python3 "$SERVER_PY" > /dev/null 2> "$WORK/$name.log" &
    SERVER_PIDS="$SERVER_PIDS $!"
    local i=0
    while [ ! -s "$port_file" ] && [ "$i" -lt 100 ]; do
        sleep 0.05
        i=$((i + 1))
    done
    printf 'http://127.0.0.1:%s' "$(cat "$port_file" 2>/dev/null)"
}

# as_a / as_b <script> [args...] — run a talk script as machine A / B.
as_a() {
    local script="$1"; shift
    env TALK_HOST_URL="$HOST" TALK_REMOTE_STATE_DIR="$WORK/a-state" \
        TALK_SESSIONS_BASE="$WORK/a-local" sh "$TALK_DIR/$script" "$@"
}
as_b() {
    local script="$1"; shift
    env TALK_HOST_URL="$HOST" TALK_REMOTE_STATE_DIR="$WORK/b-state" \
        TALK_SESSIONS_BASE="$WORK/b-local" sh "$TALK_DIR/$script" "$@"
}

extract_code() {
    sed -n 's/.*Pair code: \([a-z0-9]*\)\..*/\1/p'
}

file_mode() {
    stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null
}

HOST="$(start_server main)"
printf '# talks-server: %s\n' "$HOST"
assert_eq "$(curl -s "$HOST/healthz")" '{"ok": true}' "server /healthz responds"

# ---------------------------------------------------------------------------
printf '\n# --- TC-010: remote new + connect ---\n'
out_a="$(as_a new.sh "Hãy review hàm X")"
assert_success $? "TC-010 new.sh (remote) exits 0"
CODE="$(printf '%s' "$out_a" | extract_code)"
assert_eq "${#CODE}" "16" "TC-010 remote pair code has 16 chars"
case "$CODE" in
    *[!abcdefghjkmnpqrstuvwxyz23456789]*) charset_ok=no ;;
    *) charset_ok=yes ;;
esac
assert_eq "$charset_ok" "yes" "TC-010 remote pair code uses the local charset"
assert_file_exists "$WORK/a-state/$CODE.json" "TC-010 initiator token record written"
assert_eq "$(file_mode "$WORK/a-state/$CODE.json")" "600" "TC-010 initiator token record is mode 600"
assert_eq "$("$_JQ" -r .role "$WORK/a-state/$CODE.json")" "initiator" "TC-010 record role=initiator"
assert_eq "$(ls "$WORK/a-local" 2>/dev/null | wc -l | tr -d ' ')" "0" "TC-010 no local session dir created in remote mode"

out_b="$(as_b connect.sh "$CODE")"
assert_success $? "TC-010 connect.sh (remote) exits 0"
assert_eq "$out_b" "Đã kết nối phiên $CODE. Tin nhắn mở đầu: \"Hãy review hàm X\"" "TC-010 peer receives opening message"
assert_eq "$("$_JQ" -r .role "$WORK/b-state/$CODE.json")" "peer" "TC-010 record role=peer"

SJSON="$WORK/main-data/$CODE/session.json"
assert_eq "$("$_JQ" -r .status "$SJSON")" "connected" "TC-010 server session status=connected"
assert_eq "$("$_JQ" -r '.initiator | startswith("sha256:")' "$SJSON")" "true" "TC-010 server stores initiator token hash only"
assert_eq "$("$_JQ" -r '.peer | startswith("sha256:")' "$SJSON")" "true" "TC-010 server stores peer token hash only"
tok_a="$("$_JQ" -r .token "$WORK/a-state/$CODE.json")"
if grep -q "$tok_a" "$SJSON" "$WORK/main.log"; then leaked=yes; else leaked=no; fi
assert_eq "$leaked" "no" "TC-010 plaintext token not in server storage or log"

# ---------------------------------------------------------------------------
printf '\n# --- TC-011: remote send + watcher ---\n'
WATCH_OUT="$WORK/watch_a.out"
env TALK_REMOTE_STATE_DIR="$WORK/a-state" TALK_SESSIONS_BASE="$WORK/a-local" \
    sh "$TALK_DIR/watch.sh" "$CODE" 1 initiator > "$WATCH_OUT" 2> "$WORK/watch_a.err" &
WATCH_PID=$!

out="$(as_b send.sh "$CODE" "Hàm X lỗi ở dòng 42")"
assert_eq "$out" "Tin nhắn đã được gửi (phiên $CODE, người gửi: peer)." "TC-011 peer send confirmed with role from token"
out="$(as_a send.sh "$CODE" "Cảm ơn, tôi sẽ fix")"
assert_eq "$out" "Tin nhắn đã được gửi (phiên $CODE, người gửi: initiator)." "TC-011 initiator send confirmed"
as_b send.sh "$CODE" "Dòng thứ nhất
dòng thứ hai" > /dev/null

i=0
while [ "$(wc -l < "$WATCH_OUT")" -lt 3 ] && [ "$i" -lt 60 ]; do sleep 0.1; i=$((i + 1)); done
assert_eq "$(sed -n 1p "$WATCH_OUT")" "[peer] Hàm X lỗi ở dòng 42" "TC-011 watcher prints peer message in local format"
assert_eq "$(grep -c 'Cảm ơn' "$WATCH_OUT")" "0" "TC-011 watcher filters self-echo"
assert_eq "$(sed -n 2,3p "$WATCH_OUT")" "[peer] Dòng thứ nhất
dòng thứ hai" "TC-011 multi-line content printed as-is (same as local)"

out="$(as_b end.sh "$CODE")"
assert_eq "$out" "Phiên chat $CODE đã kết thúc." "TC-011 peer end confirmed"
i=0
while kill -0 "$WATCH_PID" 2>/dev/null && [ "$i" -lt 60 ]; do sleep 0.1; i=$((i + 1)); done
if kill -0 "$WATCH_PID" 2>/dev/null; then exited=no; kill "$WATCH_PID"; else exited=yes; fi
assert_eq "$exited" "yes" "TC-011 watcher exits after sentinel"
wait "$WATCH_PID" 2>/dev/null
assert_eq "$?" "0" "TC-011 watcher exit code 0"
assert_eq "$(tail -n 1 "$WATCH_OUT")" "[Session Ended] Phiên chat đã kết thúc." "TC-011 watcher prints session-ended line"
assert_eq "$("$_JQ" -s -c '[.[].sequence_number]' "$WORK/main-data/$CODE/messages.log")" "[1,2,3,4,5]" "TC-011 server seq contiguous incl. sentinel"

out="$(as_a end.sh "$CODE")"
assert_eq "$out" "Phiên chat đã được kết thúc trước đó." "TC-011 second end is idempotent"

# ---------------------------------------------------------------------------
printf '\n# --- TC-012: remote connect errors ---\n'
err="$(as_b connect.sh "abcdefghjkmnpqrs" 2>&1 >/dev/null)"
assert_fail $? "TC-012 unknown code fails"
assert_eq "$(printf '%s' "$err" | cut -d']' -f1)" "[ERR_TALK_SESSION_NOT_FOUND" "TC-012 unknown code -> ERR_TALK_SESSION_NOT_FOUND"
assert_eq "$(ls "$WORK/b-state" | grep -c abcdefghjkmnpqrs)" "0" "TC-012 no token record for failed connect"

CODE2="$(as_a new.sh "Q2" | extract_code)"
as_b connect.sh "$CODE2" > /dev/null
err="$(env TALK_HOST_URL="$HOST" TALK_REMOTE_STATE_DIR="$WORK/c-state" sh "$TALK_DIR/connect.sh" "$CODE2" 2>&1 >/dev/null)"
assert_eq "$(printf '%s' "$err" | cut -d']' -f1)" "[ERR_TALK_SESSION_FULL" "TC-012 third party -> ERR_TALK_SESSION_FULL"
err="$(env TALK_HOST_URL="$HOST" TALK_REMOTE_STATE_DIR="$WORK/c-state" sh "$TALK_DIR/connect.sh" "$CODE" 2>&1 >/dev/null)"
assert_eq "$(printf '%s' "$err" | cut -d']' -f1)" "[ERR_TALK_SESSION_ENDED" "TC-012 connect ended -> ERR_TALK_SESSION_ENDED"
err="$(as_a send.sh "$CODE" "late" 2>&1 >/dev/null)"
assert_eq "$(printf '%s' "$err" | cut -d']' -f1)" "[ERR_TALK_SESSION_ENDED" "TC-012 send to ended remote session -> ERR_TALK_SESSION_ENDED"
err="$(env TALK_REMOTE_STATE_DIR="$WORK/c-state" sh "$TALK_DIR/connect.sh" "$CODE2" 2>&1 >/dev/null)"
assert_eq "$(printf '%s' "$err" | cut -d']' -f1)" "[ERR_TALK_REMOTE_UNAVAILABLE" "TC-012 remote code without TALK_HOST_URL -> clear error"

# ---------------------------------------------------------------------------
printf '\n# --- TC-013: wrong token ---\n'
lines_before="$(wc -l < "$WORK/main-data/$CODE2/messages.log")"
rec="$WORK/b-state/$CODE2.json"
"$_JQ" '.token = "forged-token"' "$rec" > "$rec.tmp" && mv "$rec.tmp" "$rec"
err="$(as_b send.sh "$CODE2" "spoof" 2>&1 >/dev/null)"
assert_fail $? "TC-013 send with forged token fails"
assert_eq "$(printf '%s' "$err" | cut -d']' -f1)" "[ERR_TALK_FORBIDDEN" "TC-013 forged token -> ERR_TALK_FORBIDDEN"
assert_eq "$(wc -l < "$WORK/main-data/$CODE2/messages.log")" "$lines_before" "TC-013 nothing appended"

# ---------------------------------------------------------------------------
printf '\n# --- TC-017: concurrent sends serialized by server ---\n'
CODE3="$(as_a new.sh "Q3" | extract_code)"
as_b connect.sh "$CODE3" > /dev/null
send_pids=""
n=1
while [ "$n" -le 20 ]; do
    as_a send.sh "$CODE3" "a$n" > /dev/null 2>&1 &
    send_pids="$send_pids $!"
    as_b send.sh "$CODE3" "b$n" > /dev/null 2>&1 &
    send_pids="$send_pids $!"
    n=$((n + 1))
done
send_failures=0
for pid in $send_pids; do
    wait "$pid" || send_failures=$((send_failures + 1))
done
assert_eq "$send_failures" "0" "TC-017 all 40 concurrent sends succeeded"
seqs="$("$_JQ" -s -c '[.[].sequence_number]' "$WORK/main-data/$CODE3/messages.log")"
expected="$(python3 -c 'print("[" + ",".join(str(i) for i in range(1, 42)) + "]")')"
assert_eq "$seqs" "$expected" "TC-017 41 rows with seq 1..41 unique and contiguous"

# ---------------------------------------------------------------------------
printf '\n# --- TC-014: rate limit on failed lookups ---\n'
HOST_RL="$(start_server rl TALK_FAIL_LIMIT=3)"
last=""
k=0
while [ "$k" -lt 5 ]; do
    last="$(env TALK_HOST_URL="$HOST_RL" TALK_REMOTE_STATE_DIR="$WORK/rl-state" \
        sh "$TALK_DIR/connect.sh" "zzzzzzzzzzzzzzzz" 2>&1 >/dev/null | cut -d']' -f1)"
    k=$((k + 1))
done
assert_eq "$last" "[ERR_TALK_RATE_LIMITED" "TC-014 repeated bad codes -> ERR_TALK_RATE_LIMITED"
assert_eq "$(curl -s -o /dev/null -w '%{http_code}' "$HOST_RL/healthz")" "200" "TC-014 /healthz not rate limited"

# ---------------------------------------------------------------------------
printf '\n# --- TC-015: optional shared secret ---\n'
HOST_S="$(start_server sec TALK_SHARED_SECRET=s3cret-value)"
err="$(env TALK_HOST_URL="$HOST_S" TALK_REMOTE_STATE_DIR="$WORK/s-state" sh "$TALK_DIR/new.sh" "Q" 2>&1 >/dev/null)"
assert_eq "$(printf '%s' "$err" | cut -d']' -f1)" "[ERR_TALK_FORBIDDEN" "TC-015 missing secret -> ERR_TALK_FORBIDDEN"
printf 'TALK_HOST_URL=%s\nTALK_SHARED_SECRET="s3cret-value"\n' "$HOST_S" > "$WORK/talk.conf"
out="$(env TALK_CONF="$WORK/talk.conf" TALK_REMOTE_STATE_DIR="$WORK/s-state" sh "$TALK_DIR/new.sh" "Q")"
assert_success $? "TC-015 secret from talk.conf -> success"
assert_eq "$(printf '%s' "$out" | extract_code | wc -c | tr -d ' ')" "16" "TC-015 remote code returned with secret"
assert_eq "$(curl -s -o /dev/null -w '%{http_code}' "$HOST_S/healthz")" "200" "TC-015 /healthz open without secret"

# ---------------------------------------------------------------------------
printf '\n# --- TC-016: server unreachable + local mode unchanged ---\n'
err="$(env TALK_HOST_URL="http://127.0.0.1:9" TALK_REMOTE_STATE_DIR="$WORK/d-state" sh "$TALK_DIR/new.sh" "Q" 2>&1 >/dev/null)"
assert_fail $? "TC-016 unreachable server fails"
assert_eq "$(printf '%s' "$err" | cut -d']' -f1)" "[ERR_TALK_REMOTE_UNAVAILABLE" "TC-016 unreachable -> ERR_TALK_REMOTE_UNAVAILABLE"
assert_eq "$(ls "$WORK/d-state" 2>/dev/null | wc -l | tr -d ' ')" "0" "TC-016 no token record written"

out="$(env TALK_SESSIONS_BASE="$WORK/l-local" TALK_REMOTE_STATE_DIR="$WORK/l-state" sh "$TALK_DIR/new.sh" "Q local")"
LCODE="$(printf '%s' "$out" | extract_code)"
assert_eq "${#LCODE}" "6" "TC-016 no TALK_HOST_URL -> local 6-char code"
assert_file_exists "$WORK/l-local/$LCODE/session.json" "TC-016 local session.json created"

out="$(env TALK_HOST_URL="$HOST" TALK_MODE=local TALK_SESSIONS_BASE="$WORK/l-local" \
    TALK_REMOTE_STATE_DIR="$WORK/l-state" sh "$TALK_DIR/new.sh" "Q forced local")"
assert_eq "$(printf '%s' "$out" | extract_code | wc -c | tr -d ' ')" "6" "TC-016 TALK_MODE=local forces local even with host set"

finish_tests
