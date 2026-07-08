Join an existing agent-talk session

Arguments: $ARGUMENTS

Parse `$ARGUMENTS` as the pair code of the session to join.

## Steps

1. Run via the Bash tool:
   ```
   scripts/talk/connect.sh "$ARGUMENTS"
   ```
2. If exit 0: relay the connection confirmation and opening message from stdout to the user. The session is now active — the other agent's opening question has been delivered.
3. If exit non-zero: relay the error message from stderr to the user verbatim and stop.
