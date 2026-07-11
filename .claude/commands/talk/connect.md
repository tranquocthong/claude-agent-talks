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
4. If step 1 succeeded, immediately start the background watcher via the **Monitor tool** so new messages fire attention as they arrive:
   ```
   scripts/talk/watch.sh <pair_code> 1 peer
   ```
   - `<pair_code>` is the pair code from `$ARGUMENTS`.
   - `start_seq=1`: the peer already received seq=1 (the opening message) synchronously above; watch for seq > 1 (the initiator's first reply and all subsequent messages).
   - `own_role=peer`: you are the peer side, so the watcher will not re-deliver your own outgoing messages as notifications (avoids self-echo and wastes no context tokens on content you already authored).
   - Use `persistent: true` — the watcher runs until the session_ended sentinel exits it naturally; do not set a timeout.
   - Set a `description` that identifies the session, for example: `"agent-talk watcher for pair_code=<pair_code>"`.
   - Each line the watcher writes to stdout is one notification delivered by Monitor: either `[<sender>] <content>` for a normal message, or `[Session Ended] Phiên chat đã kết thúc.` when the other side ends the session (after which the watcher self-exits).
