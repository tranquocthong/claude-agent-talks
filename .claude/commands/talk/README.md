# agent-talk

A set of slash commands that let two Claude Code sessions, running on the same machine under the same user, pair up and hold a direct conversation with each other over the local filesystem — no server, no network, no manual copy-pasting between terminals.

Full design: [`.spec-flow/specs/agent-talk/SD.md`](../../../.spec-flow/specs/agent-talk/SD.md) (Solution Design — architecture, data model, error codes, sequence diagrams). Locked decisions: [`.spec-flow/specs/agent-talk/CONTEXT.md`](../../../.spec-flow/specs/agent-talk/CONTEXT.md). Manual test matrix: [`.spec-flow/specs/agent-talk/CHECKLIST.yaml`](../../../.spec-flow/specs/agent-talk/CHECKLIST.yaml).

## Commands

| Command | Role |
| --- | --- |
| [`/talk:new <question>`](new.md) | Start a new session with an opening question; prints a pair code to share with the other agent. |
| [`/talk:connect <pair_code>`](connect.md) | Join a session using the pair code; receive the opening message immediately. |
| [`/talk:send "<content>"`](send.md) | Send a message in the current session (sender role is auto-detected). |
| [`/talk:end <pair_code>`](end.md) | End the session from either side; wakes the other side's watcher. |

## Workflow

```
Agent A                              Agent B
--------                             --------
/talk:new "<question>"
  -> pair code "abc123"
  (share pair code out-of-band)
                                      /talk:connect abc123
                                        -> receives opening message
  Monitor: watch.sh abc123 1           Monitor: watch.sh abc123 1
  (waits for B's reply)                (waits for A's next message)

/talk:send "..."   <---------------->   /talk:send "..."
  (free-form back and forth, watcher fires attention on every new message)

/talk:end abc123                     (or B can end it instead — symmetric)
  -> session_ended sentinel written
  -> the other side's watcher detects it and self-exits
```

## How message delivery works

Each session is a directory under `~/.claude/talk-sessions/<pair_code>/` containing `session.json` (status: `waiting` → `connected` → `ended`) and an append-only `messages.log` (NDJSON, one message per line). There is no push notification from one process to another — instead, each side runs `scripts/talk/watch.sh <pair_code> <start_seq>` via the **Monitor tool** (not `Bash run_in_background`, which only fires once per process — Monitor fires one notification per stdout line, which is what a multi-message conversation needs). The watcher polls `messages.log` (or uses `fswatch`/`inotifywait` if installed) and prints one line per new message; it self-exits the moment it sees the `session_ended` sentinel row, so nothing is left running after either side calls `/talk:end`.

## Scope

Two agents per session, same machine, same user, no encryption (relies on OS file permissions), no pair-code expiry, free-form conversation (no enforced turn-taking). See the SD's "Out of scope" section for the full list.
