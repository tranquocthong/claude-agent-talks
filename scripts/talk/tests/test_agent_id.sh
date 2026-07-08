#!/usr/bin/env sh
# test_agent_id.sh — stable agent identity (get_stable_agent_id)
set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LIB_DIR="$(cd "$SCRIPT_DIR/../lib" && pwd)"

. "$SCRIPT_DIR/helpers.sh"

if [ ! -f "$LIB_DIR/agent_id.sh" ]; then
    echo "not ok 0 - FATAL: $LIB_DIR/agent_id.sh not found — cannot run tests"
    exit 1
fi
. "$LIB_DIR/agent_id.sh"

echo "# test_agent_id.sh — stable per-session agent identity"

# --- basic output shape ---
id1="$(get_stable_agent_id)"
case "$id1" in
    ''|*[!0-9]*)
        printf 'not ok 1 - get_stable_agent_id returns a numeric PID\n'
        printf '#   got: %s\n' "$id1"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        ;;
    *)
        printf 'ok 1 - get_stable_agent_id returns a numeric PID\n'
        PASS_COUNT=$((PASS_COUNT + 1))
        ;;
esac
TEST_NUM=$((TEST_NUM + 1))

# --- consistency across repeated calls within the same process ancestry ---
id2="$(get_stable_agent_id)"
assert_eq "$id2" "$id1" "repeated calls within the same shell return the same id"

# --- consistency across a nested subshell (simulates an extra bash -c layer,
#     like invoking a script from within another script) ---
id3="$(bash -c ". '$LIB_DIR/agent_id.sh'; get_stable_agent_id")"
assert_eq "$id3" "$id1" "id is stable even through one extra subshell layer"

# --- consistency across a script invoked via 'bash script.sh' (the real
#     invocation pattern used by new.sh/connect.sh/send.sh) ---
cat > "${TMPDIR:-/tmp}/talk-test-agent-id-caller.sh" <<EOF
#!/usr/bin/env sh
. "$LIB_DIR/agent_id.sh"
get_stable_agent_id
EOF
chmod +x "${TMPDIR:-/tmp}/talk-test-agent-id-caller.sh"
id4="$(bash "${TMPDIR:-/tmp}/talk-test-agent-id-caller.sh")"
assert_eq "$id4" "$id1" "id is stable when invoked via 'bash script.sh' (real usage pattern)"
rm -f "${TMPDIR:-/tmp}/talk-test-agent-id-caller.sh"

finish_tests
