# agent-talk

A Claude Code skill (slash commands) that lets two Claude Code sessions running on the same machine, under the same user, pair up and hold a direct conversation with each other over the local filesystem — no server, no network, no manual copy-pasting between terminals.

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
- 195 automated shell-test assertions across 11 suites: `scripts/talk/tests/test_*.sh`.

Built with spec-flow (SD → task breakdown → TDD implementation → live verification → bug loop) and Task Master.

## Scope

Two agents per session, same machine, same user, no encryption (relies on OS file permissions), no pair-code expiry, free-form conversation (no enforced turn-taking). See the SD's "Out of scope" section for the full list.
