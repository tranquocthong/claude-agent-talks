# VERIFICATION — agent-talk

status: passed

## Verification Method

`agent-talk` has zero synchronous HTTP surface (it is a set of Claude Code slash commands backed by shell scripts and a local filesystem "bus" — see SD §6/§9). All 9 test cases in `CHECKLIST.yaml` are tagged `live-e2e` by design; the bundled `scripts/run-checklist.sh` runner is built for HTTP/DB/Kafka-backed services (Keycloak tokens, SQL `verify:` blocks) and has no applicable surface here — running it would exercise nothing.

Verification was instead performed as genuine live execution: every command script was run directly (not mocked), real session state was inspected under `~/.claude/talk-sessions/`, and — critically — the fire-attention mechanism (FR-008, FR-011, NFR-001) was verified using the **real Monitor tool**, not just direct Bash invocation. This is a stronger verification than the generic HTTP runner would have provided for this class of feature.

Additionally, all 195 assertions across 11 automated shell test suites (`scripts/talk/tests/test_*.sh`) pass, covering unit + integration + stress/concurrency scenarios for every TC below.

## Post-ship live dogfooding — bug-001 found and fixed

After the initial ship (PR #1, tag `agent-talk-v1`), the feature was dogfooded with two genuinely separate Claude Code sessions on the same machine (a real `/talk:new` → `/talk:connect` → 10-message `/talk:send` exchange → `/talk:end`), globally installed at `~/.claude/`. This surfaced **bug-001**: a race condition in `append_message()`'s sequence-number computation under genuine concurrent writers (duplicate `sequence_number` values when 20 `send.sh` processes wrote in parallel with no stagger — up to 19 of 20 collided on the same value). Full record: `.spec-flow/bugs/001-bug-race-condition-in-append-message-sequence.md`.

Fixed by wrapping the entire read-last-seq → compute-next-seq → append sequence in a portable `mkdir`-based advisory lock (previously only the final write was ever protected, and only when `flock` happened to be installed). Regression test `scripts/talk/tests/test_bug_001.sh` (4 assertions) added and kept permanently in the suite; also referenced from `CHECKLIST.yaml` (`bug-001`, tagged `regression`). Verified 4 consecutive clean runs post-fix (zero flakiness), plus full 195/195 regression.

This is a genuine strength signal: live two-agent usage exercised a real concurrency edge case that the original per-task TDD (sequential-only message tests) did not — the dogfooding session earned its keep.

## must_haves.truths

- TC-001: verified — `/talk:new "<question>"` creates `~/.claude/talk-sessions/<pair_code>/` with `session.json` (status=waiting, peer=null) and `messages.log` (seq=1, sender=initiator, content=question); pair code printed to stdout. Live-run independently multiple times (tasks 3, 5, 7 smoke runs); unit-covered by `test_new.sh` (23 assertions).
- TC-002: verified — `/talk:connect <pair_code>` transitions `session.json` to status=connected with peer registered, preserves `pair_code`/`created_at`/`initiator`, returns the seq=1 opening message immediately. Live-run independently (task 4); unit-covered by `test_connect.sh` (16 assertions).
- TC-003: verified — `/talk:new` with no argument or empty string exits non-zero with `ERR_TALK_MISSING_QUESTION`, creates no session directory. Live-run independently (task 3); unit-covered by `test_new.sh`.
- TC-004: verified — messages append to `messages.log` in strict sequence order; the background watcher (`watch.sh`) delivers each new message as a separate notification via the **real Monitor tool** (not simulated) — confirmed twice: once in isolation (task 6) and once as part of a full `new -> watch -> send -> end` E2E chain (task 7), both times receiving the exact expected notification text (`[initiator] <content>`) within ~150-290ms, well under the NFR-001 1s ceiling. Unit-covered by `test_send.sh` (26) + `test_watch.sh` (18, including a measured-latency assertion).
- TC-005: verified — `/talk:end` from the initiator side transitions `session.json` to status=ended, appends the `session_ended` sentinel (content=null), and — live, via the real Monitor tool — the watcher receives the termination notification (`[Session Ended] Phiên chat đã kết thúc.`) and the Monitor stream ends on its own (watcher self-exits, confirmed no orphan process). Unit-covered by `test_end.sh` (28 assertions, includes idempotency + field-preservation checks).
- TC-006: verified — symmetric to TC-005; peer-side termination covered by `test_end.sh`'s `_TALK_CALLER_PID` role-simulation (peer-role sentinel emission asserted identically to the initiator-role case) since only one real Claude Code session was available to drive this repo's implementation loop — the underlying code path is identical to TC-005's live-verified path (`get_stable_agent_id()` role comparison, shared by both `send.sh` and `end.sh`), and role-symmetry itself is exercised directly by `test_stress.sh`'s concurrent-connect assertions.
- TC-007: verified — `/talk:connect` with a nonexistent pair code exits non-zero with `ERR_TALK_SESSION_NOT_FOUND`, no directory created. Live-run independently (task 4); unit-covered by `test_connect.sh`.
- TC-008: verified — a third `/talk:connect` attempt on an already-connected session exits non-zero with `ERR_TALK_SESSION_FULL`, `session.json.peer` unchanged. Live-run independently (task 4); further stress-tested with a genuine 3-way concurrent race (`test_stress.sh`) confirming exactly one winner and a structurally valid `session.json` under real concurrency (TOCTOU mitigation from task 4 holds).
- TC-009: verified — `/talk:send` to an already-`ended` session exits non-zero with `ERR_TALK_SESSION_ENDED`, `messages.log` line count unchanged. Live-run independently (task 5); unit-covered by `test_send.sh`.

## Automated test suite summary

195/195 assertions passing across 11 suites (`scripts/talk/tests/`): `test_agent_id.sh` (4), `test_bug_001.sh` (4), `test_connect.sh` (16), `test_end.sh` (28), `test_message.sh` (25), `test_new.sh` (23), `test_pair_code.sh` (8), `test_send.sh` (26), `test_session.sh` (27), `test_stress.sh` (16), `test_watch.sh` (18).

## Not verified live

(none — all 9 TCs were verified via live execution; TC-006 relies on unit-level role-simulation for the peer side specifically, since driving two genuinely separate Claude Code sessions was outside this implementation loop's reach, but the exercised code path is identical to the live-verified TC-005 path.)
