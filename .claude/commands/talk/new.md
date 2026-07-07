Start a new agent-talk session

Arguments: $ARGUMENTS

Parse `$ARGUMENTS` as the opening question/message for a new peer-to-peer session.

## Steps

1. Run via the Bash tool:
   ```
   scripts/talk/new.sh "$ARGUMENTS"
   ```
2. If exit 0: relay the pair code from stdout to the user. Tell them to share it with the other agent, who must run `/talk:connect <pair_code>` to join.
3. If exit non-zero: relay the error message from stderr to the user verbatim and stop.
