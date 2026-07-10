# Bug Report: bug-001

<!-- spec-flow bug record — do not edit id/created fields manually -->
id: bug-001
created: 2026-07-08T07:41:14.790Z
severity: med
status: done
feature: agent-talk

## Description

Race condition in append_message() sequence_number computation under genuine concurrent writes

## Repro Steps

Create a session with new.sh. Launch 20 concurrent send.sh calls against it (10+10 via background '&' then 'wait', no stagger). Inspect messages.log.

## Expected Behaviour

messages.log has 21 lines (1 opening + 20 sent), each with a unique, contiguous sequence_number 1..21.

## Actual Behaviour

messages.log has 21 lines (no messages lost, all valid JSON), but sequence_number is NOT unique — e.g. seq=2 and seq=3 each appear on more than one line, due to a read-last-seq -> increment -> write race with no lock around the read+increment portion (append_message in scripts/talk/lib/message.sh).

## Triage (code-bug | spec-bug | srs-level): code-bug

- SD section: SD §5.1 FR-007 — "Sau khi phiên ở trạng thái `connected`, mỗi tin nhắn được ghi vào `messages.log` theo đúng thứ tự gửi, kèm sender, timestamp, và `sequence_number` tăng dần."
- Linked files: scripts/talk/lib/message.sh (append_message — root cause), scripts/talk/send.sh, scripts/talk/watch.sh (consumer of sequence_number, at risk of skipping a message on duplicate seq), scripts/talk/tests/test_bug_001.sh (repro)
- Reason: FR-007's intent ("sequence_number tăng dần") is unambiguous and correct as specified — a monotonically increasing, implicitly-unique counter. The implementation simply fails to guarantee this under genuine concurrent writers (read-last-seq → increment → write is not an atomic critical section). SD is not wrong or incomplete; code must be fixed to match it.

## Linked (FR/TC/file):

trace-impact --keywords "sequence_number,append_message,messages.log,concurrent" →
FR: FR-002, FR-003, FR-004, FR-005, FR-006, FR-007 (primary), FR-008, FR-014, FR-015
TC: TC-001, TC-002, TC-004, TC-009
Tasks: 1 (message.sh origin), 5 (send.sh), 6 (watch.sh consumer), 9, 10
Files: scripts/talk/lib/message.sh, scripts/talk/send.sh, scripts/talk/watch.sh, scripts/talk/new.sh, scripts/talk/connect.sh, scripts/talk/tests/test_message.sh, scripts/talk/tests/test_stress.sh (+ transitively-linked files, see full trace-impact output)

## Resolution log:

- 2026-07-08 — RED confirmed: `bash scripts/talk/tests/test_bug_001.sh` → 2 passed, 2 failed. `not ok 3 - bug-001: no duplicate sequence_number values under concurrent writes (expected: 0, actual: 2)`; `not ok 4 - ... contiguous 1..21 ... (actual: 1,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,3,3,3,3)` — 19 of 20 concurrent writers computed the same next_seq (2) before any of them wrote, confirming the race is severe (near-total collision, not a rare edge case) on this machine (no `flock` installed).
- 2026-07-08 — FIX: rewrote `scripts/talk/lib/message.sh`. Replaced the two-path locking (flock-when-available wrapping only the final write; fully unprotected fallback otherwise) with a single portable `mkdir`-based advisory lock (`_message_lock_acquire`/`_message_lock_release`) wrapping the ENTIRE critical section: read-last-seq → compute-next-seq → build JSON → append. `mkdir` is atomic on POSIX filesystems, so this works without depending on `flock` being installed (it isn't, on this dev machine) and closes the exact TOCTOU window that caused the bug. Includes a ~5s stale-lock force-reclaim path (mirrors the existing stale-tmp-file convention in errors.sh) in case a holder crashes without releasing.
- 2026-07-08 — GREEN confirmed: `bash scripts/talk/tests/test_bug_001.sh` → 4/4 passed, run 4 times total with zero flakiness. Full regression: all 11 test suites (`scripts/talk/tests/test_*.sh`) green, 195/195 assertions, zero regressions (includes `test_watch.sh`'s NFR-001 latency assertion, unaffected by the added lock overhead — 238ms, well under the 1s ceiling).
- 2026-07-08 — closed: user confirmed close after repro + full regression PASS. mkdir-lock fix in scripts/talk/lib/message.sh, regression test kept permanently (test_bug_001.sh + CHECKLIST.yaml bug-001 entry).
