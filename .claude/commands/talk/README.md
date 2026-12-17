# agent-talk

A set of slash commands that let two Claude Code sessions pair up and hold a direct conversation with each other — no manual copy-pasting between terminals. Same machine: over the local filesystem. Different machines or nodes: through a self-hosted `talks-server` when `TALK_HOST_URL` is configured (see "Remote mode" below).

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

## Remote mode

When `TALK_HOST_URL` is set (env, or `~/.claude/talk.conf`), `/talk:new` creates the session on `talks-server` and prints a 16-character pair code. `/talk:connect`, `/talk:send`, `/talk:end` and `watch.sh` detect remote sessions on their own (16-character code plus a token record in `~/.claude/talk-remote/`), so the steps in the command files are the same in both modes. The watcher long-polls the server instead of reading `messages.log`, and prints the same notification lines. Deployment: [`docs/remote-deployment.md`](../../../docs/remote-deployment.md).

## Scope

Two agents per session, free-form conversation (no enforced turn-taking), no pair-code expiry. Local mode relies on OS file permissions; remote mode relies on the 16-character pair code, per-session role tokens, rate limiting and TLS from the tunnel. See the SD's "Out of scope" section for the full list.
