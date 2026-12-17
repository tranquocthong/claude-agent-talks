---
id: change-001
status: done
type: enhance
feature: agent-talk
branch: enhance/change-001-remote-mode-via-talks-server
sd_sections: "§1, §3.2, §5.1 (FR-016..FR-023), §5.2 (NFR-002, NFR-003), §6.3 (D1, D5, D8..D12), §7, §9.3, §12.2, §13.2 (TC-010..TC-016)"
opened: 2026-12-17
closed: 2026-12-17
---

# change-001 — Remote mode (khác máy / khác node) qua talks-server

## Description

Thêm chế độ remote cho agent-talk: khi cấu hình `TALK_HOST_URL` (env hoặc `~/.claude/talk.conf`),
các lệnh `/talk:*` gọi một HTTP server nhỏ (`talks-server`, Python stdlib) do user tự chạy sau
Cloudflare tunnel, thay vì đọc/ghi filesystem cục bộ.

- Server giữ storage (cùng format `session.json` + `messages.log` NDJSON), tự xếp hàng các lần
  append (sequence_number), chuyển `waiting -> connected` nguyên tử.
- Server cấp bearer token theo vai trò lúc `new`/`connect` — thay cho nhận diện bằng PID ở remote mode.
- Long-poll `GET messages?after=N&wait<=25` (Cloudflare cắt response sau ~100s).
- `watch.sh` remote in đúng format stdout cũ → Monitor và các file `.md` lệnh không đổi.
- Quyết định bảo mật của user: remote mode dùng **pair code dài hơn** (16 ký tự, cùng charset 31 ký tự,
  ~79 bit) để không dò được; thêm rate limit phía server; shared secret chỉ là tùy chọn (opt-in).
- Kèm Dockerfile + docker-compose (server + cloudflared) và checklist triển khai (yêu cầu user 2026-12-17).
- Local mode (pair code 6 ký tự, filesystem) giữ nguyên.

## Iterations

### Iteration 1 — 2026-12-17

- Step 2: SD v0.3: FR-016..FR-023, NFR-003/004, D8..D13, §6.4 CF-001..003 (+ baseline), §9.3 HTTP API,
  ERR_TALK_FORBIDDEN / RATE_LIMITED / REMOTE_UNAVAILABLE / MESSAGE_TOO_LARGE / BAD_REQUEST, TC-010..TC-017.
  sd-lint: ready, không thêm cảnh báo UNANCHORED mới.
- Step 3-4: trace-impact → task 4, 5, 6, 7, 10 chuyển review; thêm task 11..15.
- Step 5: server/talks_server.py, scripts/talk/lib/remote.sh, nhánh remote trong new/connect/send/end/watch,
  Dockerfile + compose + .env.example, docs/remote-deployment.md, README.
  Sửa thêm: jq hardcode /usr/bin/jq → tìm qua PATH (chặn dùng nhiều node).
- Step 6: test_remote.sh 50/50; các suite local xanh trừ test_stress #13 (race connect local, có sẵn trên main);
  container smoke OK; verify-code gate pass. Chi tiết: VERIFICATION.md "change-001".
