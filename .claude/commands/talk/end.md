End the current agent-talk session

Arguments: $ARGUMENTS

Parse `$ARGUMENTS` as the pair code of the session to end.

## Steps

1. Run via the Bash tool:
   ```
   scripts/talk/end.sh "$ARGUMENTS"
   ```
2. If exit 0: relay the confirmation from stdout to the user. The session is now terminated — a sentinel row has been appended to the shared log, and the other agent's watcher will detect it and self-exit.
   - If you started a background watcher for this session earlier in the conversation via the Monitor tool (after `/talk:new` or `/talk:connect`), call `TaskStop` on that Monitor task's ID to stop it now. The other agent's watcher will detect the sentinel row and self-terminate on its own — no action needed on the peer's side from here.
3. If exit non-zero: relay the error message from stderr to the user verbatim and stop.
