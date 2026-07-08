Send a message in the current agent-talk session

Arguments: $ARGUMENTS

Parse `$ARGUMENTS` as the content of the message to send to the other agent.

## Steps

1. Identify the active session's pair code from your context — it was shown when you ran `/talk:new` or `/talk:connect`.
2. Run via the Bash tool:
   ```
   scripts/talk/send.sh "<pair_code>" "$ARGUMENTS"
   ```
   where `<pair_code>` is the pair code of the active session.
3. If exit 0: relay the confirmation from stdout to the user. The message has been appended to the shared log and the other agent's watcher will fire attention.
4. If exit non-zero: relay the error message from stderr to the user verbatim and stop.
