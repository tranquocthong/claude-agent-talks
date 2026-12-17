# Triển khai talks-server (agent-talk remote mode)

Tài liệu này hướng dẫn chạy `talks-server` sau Cloudflare tunnel để hai agent Claude Code ở hai máy hoặc node khác nhau trò chuyện được với nhau qua `/talk:*`. Thiết kế nằm ở SD §9.3 và các quyết định D8–D13 trong [`.spec-flow/specs/agent-talk/SD.md`](../.spec-flow/specs/agent-talk/SD.md).

```
máy A (claude) ─┐                                       ┌─ talks-server (container, không mở port ra host)
                ├─ curl ─► https://talk.<domain> (CF) ─► cloudflared ─► talks-server:8787
máy B (claude) ─┘                                       └─ volume talk-data (/data)
```

## 1. Chuẩn bị

- [ ] Một máy chạy Docker (và Docker Compose v2) để làm host cho server.
- [ ] Một domain đã nằm trên Cloudflare và có quyền vào Zero Trust > Networks > Tunnels.
- [ ] Mỗi máy client có `curl` và `jq` trong `PATH`. Script tự tìm `jq` qua `PATH` nên không cần đặt ở `/usr/bin`.
- [ ] Đã chọn subdomain riêng cho server, ví dụ `talk.<domain>`. Không dùng chung host với app khác.

## 2. Tạo tunnel trên Cloudflare

- [ ] Zero Trust > Networks > Tunnels > **Create a tunnel**, chọn kiểu **Cloudflared**, đặt tên (ví dụ `agent-talk`).
- [ ] Copy **tunnel token** ở bước cài connector. Chỉ cần token, không chạy lệnh cài đặt Cloudflare đưa ra.
- [ ] Tab **Public Hostname**: thêm `talk.<domain>`, Service type `HTTP`, URL `talks-server:8787`. Đây là tên service trong compose, cloudflared gọi tới qua mạng nội bộ của compose.
- [ ] Không bật cache cho hostname này. Server đã trả `Cache-Control: no-store`; nếu có Cache Rule áp cho cả zone thì thêm rule **Bypass cache** cho `talk.<domain>`.

## 3. Cấu hình và khởi động server

```bash
cd server
cp .env.example .env
chmod 600 .env
# Điền TUNNEL_TOKEN=<token ở bước 2>
# Tùy chọn: TALK_SHARED_SECRET=<chuỗi ngẫu nhiên>, ví dụ từ: openssl rand -base64 32
docker compose up -d --build
docker compose ps        # talks-server phải ở trạng thái healthy
docker compose logs -f cloudflared   # chờ dòng "Registered tunnel connection"
```

- [ ] `server/.env` không bị commit. `.env` đã nằm trong `.gitignore` của repo.
- [ ] `talks-server` ở trạng thái `healthy`, cloudflared đã đăng ký connection.
- [ ] Compose **không** publish port của `talks-server` ra host. Giữ nguyên như vậy: `TALK_TRUST_CF_HEADER=1` chỉ an toàn khi request duy nhất đi vào là qua cloudflared. Nếu buộc phải mở port trực tiếp thì đặt `TALK_TRUST_CF_HEADER=0`.

## 4. Kiểm tra từ bên ngoài

```bash
curl -s https://talk.<domain>/healthz          # {"ok": true}
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://talk.<domain>/v1/sessions/zzzzzzzzzzzzzzzz/connect
# 404 khi không bật shared secret, 401 khi có bật
```

- [ ] `/healthz` trả `{"ok": true}` qua domain thật.
- [ ] Gọi connect bằng pair code bịa trả về 404 hoặc 401, không phải 5xx hay 52x.

## 5. Cấu hình từng máy client

1. Cài skill lên máy (mục Install trong README gốc). Nếu đã cài bản global từ trước thì copy lại toàn bộ `scripts/talk/`, vì bản mới có thêm `lib/remote.sh`.
2. Tạo `~/.claude/talk.conf`. File chứa secret nên đặt quyền 600:

```bash
cat > ~/.claude/talk.conf <<'EOF'
TALK_HOST_URL=https://talk.<domain>
# Bật nếu server đặt TALK_SHARED_SECRET:
# TALK_SHARED_SECRET=<cùng giá trị với server>
# Bật nếu hostname được bảo vệ bằng Cloudflare Access service token:
# TALK_CF_ACCESS_CLIENT_ID=<id>.access
# TALK_CF_ACCESS_CLIENT_SECRET=<secret>
EOF
chmod 600 ~/.claude/talk.conf
```

- [ ] `TALK_HOST_URL` giống nhau trên mọi máy tham gia.
- [ ] Biến môi trường cùng tên sẽ thắng giá trị trong file. Muốn tạo phiên local trên máy đã cấu hình remote thì đặt `TALK_MODE=local`.
- [ ] Token vai trò của từng phiên nằm ở `~/.claude/talk-remote/<pair_code>.json`, quyền 600. Không chia sẻ các file này.

## 6. Smoke test giữa hai máy

- [ ] Máy A: `/talk:new Kiểm tra remote`. Output có pair code **16 ký tự**.
- [ ] Máy B: `/talk:connect <code>`. Thấy ngay tin mở đầu.
- [ ] Hai bên gửi qua lại bằng `/talk:send`. Watcher (Monitor) của bên kia hiện `[peer] ...` hoặc `[initiator] ...` trong khoảng 1 giây.
- [ ] Một bên chạy `/talk:end <code>`. Watcher bên kia in `[Session Ended] Phiên chat đã kết thúc.` rồi tự dừng.
- [ ] Trong repo này có thể chạy bộ test tự động ở máy local: `sh scripts/talk/tests/test_remote.sh` (cần `python3`).

## 7. Bảo mật

| Lớp | Mặc định | Ghi chú |
| --- | --- | --- |
| Pair code 16 ký tự (khoảng 79 bit) | Luôn bật | Quyết định chính (SD D10). Chỉ chia sẻ code qua kênh tin cậy. Khi phiên đã `connected` thì code không còn đủ để gửi tin. |
| Token vai trò cho từng phiên | Luôn bật | Server chỉ lưu SHA-256. Mất file token thì máy đó không gửi tiếp được vào phiên. |
| Rate limit theo IP | 120 req/phút, 20 lần thất bại / 10 phút | Chỉnh qua `TALK_RATE_LIMIT_PER_MIN`, `TALK_FAIL_LIMIT`, `TALK_FAIL_WINDOW_SEC`. |
| Shared secret | Tắt | Bật bằng `TALK_SHARED_SECRET` ở server và trên mọi client. |
| Cloudflare Access | Tắt | Tạo Access application cho `talk.<domain>` với policy **Service Auth**, cấp service token cho từng máy. |
| TLS | Cloudflare | Đoạn từ cloudflared tới server đi trong mạng nội bộ của compose. |

- [ ] Nhớ rằng nội dung tin nhắn đi thẳng vào context của agent bên kia. Chỉ ghép phiên với agent mà bạn tin cậy.
- [ ] Log server chỉ có IP, method, path (pair code đã được che còn 4 ký tự đầu) và status. Server không log body hay header.

## 8. Vận hành

- [ ] **Dữ liệu**: volume `agent-talk_talk-data`. Mỗi phiên là `/data/<pair_code>/` gồm `session.json` và `messages.log`, cùng format với local mode.
- [ ] **Dọn dẹp**: phiên `ended` không có hoạt động quá `TALK_RETENTION_DAYS` ngày (mặc định 30, đặt 0 để tắt) bị xoá; server quét mỗi giờ. Phiên `waiting` không bao giờ tự hết hạn (SD D2).
- [ ] **Backup** (nếu cần lưu lịch sử): `docker run --rm -v agent-talk_talk-data:/data -v "$PWD":/backup alpine tar czf /backup/talk-data.tgz -C /data .`
- [ ] **Nâng cấp**: `git pull && docker compose up -d --build`. Phiên đang mở vẫn còn vì dữ liệu nằm trên volume; watcher tự thử lại trong lúc server khởi động lại.
- [ ] **Rollback**: checkout commit trước rồi `docker compose up -d --build`. Format dữ liệu không đổi giữa các phiên bản trong change-001.
- [ ] **Giới hạn**: chỉ chạy **một** instance trên một volume (SD D13). Không scale ngang.

## 9. Xử lý sự cố

| Triệu chứng | Nguyên nhân thường gặp | Cách xử lý |
| --- | --- | --- |
| `ERR_TALK_REMOTE_UNAVAILABLE` | Sai `TALK_HOST_URL`, tunnel chưa lên, server chưa healthy | `curl https://talk.<domain>/healthz`; `docker compose logs cloudflared talks-server` |
| `ERR_TALK_FORBIDDEN` khi gửi | File token sai hoặc mất, hoặc sai shared secret | Kiểm tra `~/.claude/talk-remote/<code>.json` và `TALK_SHARED_SECRET` |
| `ERR_TALK_RATE_LIMITED` | Nhập sai code nhiều lần, hoặc nhiều agent sau cùng một IP NAT | Chờ hết cửa sổ, hoặc tăng `TALK_FAIL_LIMIT` / `TALK_RATE_LIMIT_PER_MIN` |
| Watcher log `retrying in Ns` | Tunnel chập chờn | Watcher tự thử lại (tối đa 30 giây mỗi lần) và không mất tin, vì nó đọc lại từ `after=<seq cuối>` |
| HTTP 524 trong log cloudflared | Request bị giữ quá 100 giây | Không xảy ra với long-poll 25 giây. Nếu gặp, kiểm tra proxy chen giữa có giữ request không |
| `/talk:connect` báo cần `TALK_HOST_URL` | Máy B chưa cấu hình remote | Làm mục 5 trên máy B |
