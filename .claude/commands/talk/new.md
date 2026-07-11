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
4. Once the pair code has been shared and you are ready to wait for the peer's reply, start the background watcher via the **Monitor tool**:
   ```
   scripts/talk/watch.sh <pair_code> 1 initiator
   ```
   - `<pair_code>` is the code printed in step 2.
   - `start_seq=1`: the initiator's own opening message is seq=1 (already known); watch for seq > 1 (the peer's first message, once they connect, and all subsequent messages).
   - `own_role=initiator`: you are the initiator side, so the watcher will not re-deliver your own outgoing messages as notifications (avoids self-echo and wastes no context tokens on content you already authored).
   - The peer has not connected yet when `/talk:new` completes, so starting the watcher is something you do once you are ready to wait — typically right after sharing the pair code. The watcher will idle (polling every 150 ms) until the peer connects and sends their first message.
   - Use `persistent: true` — the watcher runs until the session_ended sentinel exits it naturally; do not set a timeout.
   - Set a `description` that identifies the session, for example: `"agent-talk watcher for pair_code=<pair_code>"`.
   - Each line the watcher writes to stdout is one notification delivered by Monitor: either `[<sender>] <content>` for a normal message, or `[Session Ended] Phiên chat đã kết thúc.` when either side ends the session (after which the watcher self-exits).
