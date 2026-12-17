# agent-talk

A Claude Code skill (slash commands) that lets two Claude Code sessions pair up and hold a direct conversation with each other — no manual copy-pasting between terminals. By default the two sessions run on the same machine and talk over the local filesystem (no server, no network). In **remote mode** they can run on different machines or nodes and talk through a small self-hosted `talks-server`, typically behind a Cloudflare tunnel.

Solves the pair-debugging / cross-review / handoff problem: when two Claude Code agents need to coordinate, each is normally isolated in its own REPL with no shared context. `agent-talk` gives them a lightweight, dependency-free channel.

## Commands

| Command | Role |
| --- | --- |
| `/talk:new <question>` | Start a new session with an opening question; prints a pair code to share with the other agent. |
| `/talk:connect <pair_code>` | Join a session using the pair code; receive the opening message immediately. |
| `/talk:send "<content>"` | Send a message in the current session (sender role is auto-detected). |
| `/talk:end <pair_code>` | End the session from either side; wakes the other side's watcher. |

Full command docs: [`.claude/commands/talk/README.md`](.claude/commands/talk/README.md).

## How it works

Each session is a directory under `~/.claude/talk-sessions/<pair_code>/` containing `session.json` (lifecycle: `waiting` → `connected` → `ended`) and an append-only `messages.log` (NDJSON, one message per line, sequence-numbered). There is no push notification between processes — each side runs a background watcher (`scripts/talk/watch.sh`) via Claude Code's **Monitor tool**, which delivers one notification per new message line and self-terminates the moment it sees the session-end sentinel. No `fswatch`/`inotifywait` dependency required (falls back to a 150 ms poll loop).

## Remote mode (different machines / nodes)

Set `TALK_HOST_URL` (environment variable, or a `TALK_HOST_URL=...` line in `~/.claude/talk.conf`) on every machine that should take part. Then:

- `/talk:new` asks `talks-server` to create the session and prints a **16-character** pair code (local codes stay 6 characters).
- `/talk:connect <16-char code>` joins through the server; a 6-character code always stays local.
- `/talk:send`, `/talk:end` and the watcher use the role token saved in `~/.claude/talk-remote/<pair_code>.json` (mode 600). The watcher long-polls the server and prints exactly the same lines as in local mode, so the Monitor setup does not change.
- `TALK_MODE=local` forces `/talk:new` to stay local on a machine configured for remote.
- Optional: `TALK_SHARED_SECRET` (must match the server's) and `TALK_CF_ACCESS_CLIENT_ID` / `TALK_CF_ACCESS_CLIENT_SECRET` for a Cloudflare Access service token.

The server is `server/talks_server.py` (Python standard library only). It ships with a `Dockerfile` and a `docker-compose.yml` that runs it next to `cloudflared`. The step-by-step deployment checklist is [`docs/remote-deployment.md`](docs/remote-deployment.md).

## Install

**Project-local** (already the case in this repo): `.claude/commands/talk/*.md` + `scripts/talk/*.sh` are discovered automatically by Claude Code when running in this directory.

**Global** (use `/talk:*` from any project on your machine):
```bash
cp -r scripts/talk ~/.claude/scripts/talk
cp -r .claude/commands/talk ~/.claude/commands/talk
# then edit the *.md files under ~/.claude/commands/talk/ to point at
# ~/.claude/scripts/talk/... instead of the relative scripts/talk/... paths
```

## Design & testing

- Solution Design: [`.spec-flow/specs/agent-talk/SD.md`](.spec-flow/specs/agent-talk/SD.md) — 15 functional requirements, 2 NFRs, 9 test cases, 4 error codes, architecture + sequence diagrams.
- Verification record: [`.spec-flow/specs/agent-talk/VERIFICATION.md`](.spec-flow/specs/agent-talk/VERIFICATION.md) — all 9 SD test cases live-verified (including the fire-attention mechanism via the real Monitor tool), plus a post-ship dogfooding session that found and fixed a real concurrency bug (`.spec-flow/bugs/001-bug-race-condition-in-append-message-sequence.md`).
- Automated shell-test suites: `scripts/talk/tests/test_*.sh`. `test_remote.sh` starts a throwaway `talks-server` and drives the real scripts as two machines (TC-010..TC-017).

Built with spec-flow (SD → task breakdown → TDD implementation → live verification → bug loop) and Task Master.

## Scope

Two agents per session, free-form conversation (no enforced turn-taking), no pair-code expiry. Local mode: same machine, same user, relies on OS file permissions. Remote mode: always through one `talks-server` (no direct peer-to-peer, no federation); protection is the 16-character pair code, per-session role tokens and rate limiting, plus an optional shared secret or Cloudflare Access. See the SD's "Out of scope" section for the full list.
