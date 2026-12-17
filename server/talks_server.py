#!/usr/bin/env python3
"""talks-server: HTTP hub for agent-talk remote mode (SD §9.3, change-001).

Two Claude Code agents on different machines talk through this server instead
of a shared local filesystem. The server is the single writer for every
session, so it owns the guarantees the local mode gets from filesystem
primitives:

  - sequence_number is unique and contiguous under concurrent appends (FR-019)
  - waiting -> connected happens exactly once (FR-019)
  - role identity comes from bearer tokens, not PIDs (FR-018)
  - readers long-poll for new rows, capped at 25 s for Cloudflare (FR-020)
  - per-IP rate limiting, stricter for failed lookups (FR-021)
  - optional shared secret header (FR-022)

Storage keeps the local-mode format: <data_dir>/<pair_code>/session.json and
an append-only NDJSON messages.log. initiator/peer hold "sha256:<hex>" of the
role token; plaintext tokens are never stored or logged (NFR-003).

Python standard library only (NFR-004). Configuration is via environment:

  TALK_DATA_DIR              storage root (default /data)
  TALK_BIND                  bind address (default 0.0.0.0)
  TALK_PORT                  port (default 8787; 0 = pick a free port)
  TALK_PORT_FILE             if set, write the bound port here once listening
  TALK_SHARED_SECRET         if set, every request except /healthz must send
                             a matching X-Talk-Secret header
  TALK_TRUST_CF_HEADER       "1" to rate-limit by CF-Connecting-IP (only when
                             the server is reachable solely through cloudflared)
  TALK_RATE_LIMIT_PER_MIN    requests per IP per minute (default 120)
  TALK_FAIL_LIMIT            failed requests (401/403/404) per IP per window
                             before 429 (default 20)
  TALK_FAIL_WINDOW_SEC       window for TALK_FAIL_LIMIT (default 600)
  TALK_RETENTION_DAYS        delete ended sessions idle longer than this
                             (default 30; 0 disables)
"""

import hashlib
import hmac
import json
import os
import re
import secrets
import shutil
import signal
import sys
import threading
import time
from collections import deque
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

PAIR_CODE_CHARSET = "abcdefghjkmnpqrstuvwxyz23456789"
REMOTE_PAIR_CODE_LENGTH = 16  # 31^16 ~ 2^79 (FR-017)
PAIR_CODE_RE = re.compile(r"^[%s]{%d}$" % (PAIR_CODE_CHARSET, REMOTE_PAIR_CODE_LENGTH))

MAX_BODY_BYTES = 128 * 1024
MAX_CONTENT_BYTES = 64 * 1024
MAX_WAIT_SEC = 25
MAX_ROWS_PER_READ = 500

MSG = {
    "ERR_TALK_MISSING_QUESTION": "Cần cung cấp câu hỏi hoặc nội dung mở đầu. Ví dụ: /talk:new Hãy review hàm X cho tôi.",
    "ERR_TALK_SESSION_NOT_FOUND": "Không tìm thấy phiên chat với pair code '{code}'. Kiểm tra lại code hoặc hỏi bên kia.",
    "ERR_TALK_SESSION_FULL": "Phiên chat '{code}' đã có đủ 2 bên tham gia, không thể ghép thêm.",
    "ERR_TALK_SESSION_ENDED": "Phiên chat '{code}' đã kết thúc. Không thể gửi tin nhắn vào phiên đã đóng.",
    "ERR_TALK_FORBIDDEN": "Không có quyền thao tác trên phiên chat '{code}' (token hoặc shared secret không hợp lệ).",
    "ERR_TALK_RATE_LIMITED": "Quá nhiều yêu cầu tới talks-server. Thử lại sau ít phút.",
    "ERR_TALK_MESSAGE_TOO_LARGE": "Tin nhắn quá dài (tối đa 64 KiB).",
    "ERR_TALK_BAD_REQUEST": "Yêu cầu không hợp lệ.",
}


class ApiError(Exception):
    def __init__(self, status, code, code_arg="", message=None):
        super().__init__(code)
        self.status = status
        self.code = code
        self.message = message or MSG.get(code, code).format(code=code_arg)


def now_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def token_hash(token):
    return "sha256:" + hashlib.sha256(token.encode("utf-8")).hexdigest()


def env_int(name, default):
    raw = os.environ.get(name, "")
    try:
        return int(raw) if raw.strip() else default
    except ValueError:
        print("talks-server: invalid integer for %s=%r, using %d" % (name, raw, default), file=sys.stderr)
        return default


class Store:
    """Session storage. Every mutation runs under self.cond; readers wait on it."""

    def __init__(self, data_dir):
        self.data_dir = data_dir
        os.makedirs(data_dir, mode=0o700, exist_ok=True)
        self.cond = threading.Condition()
        self._last_seq = {}  # pair_code -> last sequence_number (cache)

    # -- paths / io -------------------------------------------------------
    def _dir(self, code):
        return os.path.join(self.data_dir, code)

    def _session_path(self, code):
        return os.path.join(self._dir(code), "session.json")

    def _log_path(self, code):
        return os.path.join(self._dir(code), "messages.log")

    def _read_session(self, code):
        if not PAIR_CODE_RE.match(code or ""):
            raise ApiError(404, "ERR_TALK_SESSION_NOT_FOUND", code)
        try:
            with open(self._session_path(code), "r", encoding="utf-8") as fh:
                return json.load(fh)
        except FileNotFoundError:
            raise ApiError(404, "ERR_TALK_SESSION_NOT_FOUND", code)

    def _write_session(self, code, session):
        path = self._session_path(code)
        tmp = "%s.tmp.%d.%s" % (path, os.getpid(), secrets.token_hex(4))
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(session, fh, ensure_ascii=False)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)

    def _last_seq_of(self, code):
        if code in self._last_seq:
            return self._last_seq[code]
        last = 0
        try:
            with open(self._log_path(code), "r", encoding="utf-8") as fh:
                for line in fh:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        last = max(last, int(json.loads(line).get("sequence_number", 0)))
                    except (ValueError, TypeError):
                        continue
        except FileNotFoundError:
            pass
        self._last_seq[code] = last
        return last

    def _append(self, code, sender, content, msg_type=None):
        seq = self._last_seq_of(code) + 1
        row = {
            "session_id": code,
            "sender": sender,
            "timestamp": now_iso(),
            "content": None if msg_type == "session_ended" else content,
            "sequence_number": seq,
            "type": msg_type,
        }
        with open(self._log_path(code), "a", encoding="utf-8") as fh:
            fh.write(json.dumps(row, ensure_ascii=False) + "\n")
            fh.flush()
            os.fsync(fh.fileno())
        self._last_seq[code] = seq
        return seq

    def _rows_after(self, code, after):
        rows = []
        try:
            with open(self._log_path(code), "r", encoding="utf-8") as fh:
                for line in fh:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        row = json.loads(line)
                    except ValueError:
                        continue
                    if int(row.get("sequence_number", 0)) > after:
                        rows.append(row)
                        if len(rows) >= MAX_ROWS_PER_READ:
                            break
        except FileNotFoundError:
            pass
        return rows

    @staticmethod
    def _role_of(session, token):
        if not token:
            return None
        h = token_hash(token)
        if hmac.compare_digest(h, session.get("initiator") or ""):
            return "initiator"
        if session.get("peer") and hmac.compare_digest(h, session["peer"]):
            return "peer"
        return None

    def _require_role(self, code, session, token):
        role = self._role_of(session, token)
        if role is None:
            raise ApiError(403, "ERR_TALK_FORBIDDEN", code)
        return role

    # -- operations -------------------------------------------------------
    def create(self, question):
        token = secrets.token_urlsafe(32)
        with self.cond:
            for _ in range(10):
                code = "".join(secrets.choice(PAIR_CODE_CHARSET) for _ in range(REMOTE_PAIR_CODE_LENGTH))
                try:
                    os.mkdir(self._dir(code), 0o700)
                    break
                except FileExistsError:
                    continue
            else:
                raise ApiError(500, "ERR_TALK_INTERNAL", message="could not allocate a pair code")
            try:
                self._write_session(code, {
                    "pair_code": code,
                    "created_at": now_iso(),
                    "status": "waiting",
                    "initiator": token_hash(token),
                    "peer": None,
                    "message_log_path": self._log_path(code),
                })
                self._last_seq[code] = 0
                self._append(code, "initiator", question)
            except Exception:
                shutil.rmtree(self._dir(code), ignore_errors=True)
                self._last_seq.pop(code, None)
                raise
            self.cond.notify_all()
        return code, token

    def connect(self, code):
        token = secrets.token_urlsafe(32)
        with self.cond:
            session = self._read_session(code)
            status = session.get("status")
            if status == "connected":
                raise ApiError(409, "ERR_TALK_SESSION_FULL", code)
            if status == "ended":
                raise ApiError(410, "ERR_TALK_SESSION_ENDED", code)
            session["status"] = "connected"
            session["peer"] = token_hash(token)
            self._write_session(code, session)
            first = self._rows_after(code, 0)
            opening = first[0].get("content") if first else ""
            self.cond.notify_all()
        return token, opening

    def send(self, code, token, content):
        with self.cond:
            session = self._read_session(code)
            role = self._require_role(code, session, token)
            if session.get("status") == "ended":
                raise ApiError(410, "ERR_TALK_SESSION_ENDED", code)
            seq = self._append(code, role, content)
            self.cond.notify_all()
        return seq, role

    def end(self, code, token):
        with self.cond:
            session = self._read_session(code)
            role = self._require_role(code, session, token)
            if session.get("status") == "ended":
                return True
            session["status"] = "ended"
            self._write_session(code, session)
            self._append(code, role, None, "session_ended")
            self.cond.notify_all()
        return False

    def read(self, code, token, after, wait):
        deadline = time.monotonic() + wait
        with self.cond:
            session = self._read_session(code)
            self._require_role(code, session, token)
            while True:
                rows = self._rows_after(code, after) if self._last_seq_of(code) > after else []
                remaining = deadline - time.monotonic()
                if rows or remaining <= 0:
                    status = self._read_session(code).get("status")
                    return status, rows
                self.cond.wait(remaining)

    def gc(self, retention_days):
        """Remove ended sessions whose log has been idle past the retention window."""
        if retention_days <= 0:
            return 0
        cutoff = time.time() - retention_days * 86400
        removed = 0
        with self.cond:
            for name in os.listdir(self.data_dir):
                if not PAIR_CODE_RE.match(name):
                    continue
                try:
                    with open(self._session_path(name), "r", encoding="utf-8") as fh:
                        status = json.load(fh).get("status")
                    if status != "ended":
                        continue
                    if os.path.getmtime(self._log_path(name)) > cutoff:
                        continue
                except (OSError, ValueError):
                    continue
                shutil.rmtree(self._dir(name), ignore_errors=True)
                self._last_seq.pop(name, None)
                removed += 1
        return removed


class RateLimiter:
    def __init__(self, per_min, fail_limit, fail_window):
        self.per_min = per_min
        self.fail_limit = fail_limit
        self.fail_window = fail_window
        self.lock = threading.Lock()
        self.reqs = {}
        self.fails = {}
        self._last_sweep = time.monotonic()

    @staticmethod
    def _prune(dq, horizon):
        while dq and dq[0] < horizon:
            dq.popleft()

    def allow(self, ip):
        now = time.monotonic()
        with self.lock:
            if now - self._last_sweep > 300:
                self._sweep(now)
            reqs = self.reqs.setdefault(ip, deque())
            fails = self.fails.setdefault(ip, deque())
            self._prune(reqs, now - 60)
            self._prune(fails, now - self.fail_window)
            if len(reqs) >= self.per_min or len(fails) >= self.fail_limit:
                return False
            reqs.append(now)
            return True

    def record_failure(self, ip):
        with self.lock:
            self.fails.setdefault(ip, deque()).append(time.monotonic())

    def _sweep(self, now):
        for table, horizon in ((self.reqs, now - 60), (self.fails, now - self.fail_window)):
            for ip in list(table):
                self._prune(table[ip], horizon)
                if not table[ip]:
                    del table[ip]
        self._last_sweep = now


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "talks-server/1"
    sys_version = ""

    # Injected by make_server()
    store = None
    limiter = None
    shared_secret = ""
    trust_cf = False

    # -- helpers ----------------------------------------------------------
    def _client_ip(self):
        if self.trust_cf:
            cf = self.headers.get("CF-Connecting-IP", "").strip()
            if cf:
                return cf
        return self.client_address[0]

    def _send_json(self, status, payload):
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _read_body(self):
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            raise ApiError(400, "ERR_TALK_BAD_REQUEST")
        if length > MAX_BODY_BYTES:
            raise ApiError(413, "ERR_TALK_MESSAGE_TOO_LARGE")
        raw = self.rfile.read(length) if length > 0 else b""
        if not raw:
            return {}
        try:
            data = json.loads(raw.decode("utf-8"))
        except (ValueError, UnicodeDecodeError):
            raise ApiError(400, "ERR_TALK_BAD_REQUEST")
        if not isinstance(data, dict):
            raise ApiError(400, "ERR_TALK_BAD_REQUEST")
        return data

    def _bearer(self):
        auth = self.headers.get("Authorization", "")
        if auth.startswith("Bearer "):
            return auth[7:].strip()
        return ""

    @staticmethod
    def _text_field(data, name):
        value = data.get(name)
        if not isinstance(value, str):
            return ""
        if len(value.encode("utf-8")) > MAX_CONTENT_BYTES:
            raise ApiError(413, "ERR_TALK_MESSAGE_TOO_LARGE")
        return value

    def log_message(self, fmt, *args):
        # Redact pair codes from access logs; never log bodies or headers.
        line = fmt % args
        line = re.sub(r"/v1/sessions/([%s]{4})[%s]+" % (PAIR_CODE_CHARSET, PAIR_CODE_CHARSET),
                      r"/v1/sessions/\1…", line)
        sys.stderr.write("%s %s %s\n" % (now_iso(), self._client_ip(), line))

    # -- dispatch ---------------------------------------------------------
    def do_GET(self):
        self._dispatch("GET")

    def do_POST(self):
        self._dispatch("POST")

    def _dispatch(self, method):
        url = urlsplit(self.path)
        parts = [p for p in url.path.split("/") if p]
        ip = self._client_ip()

        if method == "GET" and parts == ["healthz"]:
            self._send_json(200, {"ok": True})
            return

        if not self.limiter.allow(ip):
            self._send_json(429, {"error": {"code": "ERR_TALK_RATE_LIMITED",
                                            "message": MSG["ERR_TALK_RATE_LIMITED"]}})
            return

        try:
            if self.shared_secret:
                given = self.headers.get("X-Talk-Secret", "")
                if not hmac.compare_digest(given.encode("utf-8"), self.shared_secret.encode("utf-8")):
                    raise ApiError(401, "ERR_TALK_FORBIDDEN",
                                   message="Shared secret (X-Talk-Secret) thiếu hoặc không đúng. Kiểm tra TALK_SHARED_SECRET.")
            status, payload = self._route(method, parts, url.query)
        except ApiError as err:
            if err.status in (401, 403, 404):
                self.limiter.record_failure(ip)
            self._send_json(err.status, {"error": {"code": err.code, "message": err.message}})
            return
        except Exception as exc:  # unexpected: log type only, no payload data
            sys.stderr.write("talks-server: internal error: %s\n" % type(exc).__name__)
            self._send_json(500, {"error": {"code": "ERR_TALK_INTERNAL", "message": "internal error"}})
            return
        self._send_json(status, payload)

    def _route(self, method, parts, query):
        if len(parts) < 2 or parts[0] != "v1" or parts[1] != "sessions":
            raise ApiError(404, "ERR_TALK_BAD_REQUEST", message="unknown endpoint")

        if method == "POST" and len(parts) == 2:
            data = self._read_body()
            question = self._text_field(data, "question")
            if not question.strip():
                raise ApiError(400, "ERR_TALK_MISSING_QUESTION")
            code, token = self.store.create(question)
            return 201, {"pair_code": code, "role": "initiator", "token": token}

        if len(parts) != 4:
            raise ApiError(404, "ERR_TALK_BAD_REQUEST", message="unknown endpoint")
        code, action = parts[2], parts[3]

        if method == "POST" and action == "connect":
            self._read_body()
            token, opening = self.store.connect(code)
            return 200, {"pair_code": code, "role": "peer", "token": token, "opening": opening}

        if method == "POST" and action == "messages":
            data = self._read_body()
            content = self._text_field(data, "content")
            if not content:
                raise ApiError(400, "ERR_TALK_BAD_REQUEST", message="content is required")
            seq, role = self.store.send(code, self._bearer(), content)
            return 201, {"sequence_number": seq, "sender": role}

        if method == "GET" and action == "messages":
            qs = parse_qs(query)
            try:
                after = max(0, int((qs.get("after") or ["0"])[0]))
                wait = float((qs.get("wait") or ["0"])[0])
            except ValueError:
                raise ApiError(400, "ERR_TALK_BAD_REQUEST")
            wait = min(max(wait, 0.0), float(MAX_WAIT_SEC))
            status, rows = self.store.read(code, self._bearer(), after, wait)
            return 200, {"status": status, "messages": rows}

        if method == "POST" and action == "end":
            self._read_body()
            already = self.store.end(code, self._bearer())
            return 200, {"already_ended": already}

        raise ApiError(404, "ERR_TALK_BAD_REQUEST", message="unknown endpoint")


def make_server():
    data_dir = os.environ.get("TALK_DATA_DIR", "/data")
    bind = os.environ.get("TALK_BIND", "0.0.0.0")
    port = env_int("TALK_PORT", 8787)

    Handler.store = Store(data_dir)
    Handler.limiter = RateLimiter(
        per_min=env_int("TALK_RATE_LIMIT_PER_MIN", 120),
        fail_limit=env_int("TALK_FAIL_LIMIT", 20),
        fail_window=env_int("TALK_FAIL_WINDOW_SEC", 600),
    )
    Handler.shared_secret = os.environ.get("TALK_SHARED_SECRET", "")
    Handler.trust_cf = os.environ.get("TALK_TRUST_CF_HEADER", "0") == "1"

    server = ThreadingHTTPServer((bind, port), Handler)
    server.daemon_threads = True
    return server


def main():
    server = make_server()
    bound_port = server.server_address[1]
    port_file = os.environ.get("TALK_PORT_FILE")
    if port_file:
        with open(port_file, "w", encoding="utf-8") as fh:
            fh.write(str(bound_port))

    retention = env_int("TALK_RETENTION_DAYS", 30)

    def gc_loop():
        while True:
            try:
                removed = Handler.store.gc(retention)
                if removed:
                    sys.stderr.write("talks-server: gc removed %d ended session(s)\n" % removed)
            except Exception as exc:
                sys.stderr.write("talks-server: gc error: %s\n" % type(exc).__name__)
            time.sleep(3600)

    if retention > 0:
        threading.Thread(target=gc_loop, daemon=True).start()

    def stop(_signum, _frame):
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)

    sys.stderr.write("talks-server: listening on %s:%d (data=%s, shared_secret=%s, trust_cf=%s)\n" % (
        server.server_address[0], bound_port, Handler.store.data_dir,
        "on" if Handler.shared_secret else "off", "on" if Handler.trust_cf else "off"))
    sys.stderr.flush()
    server.serve_forever()
    server.server_close()
    sys.stderr.write("talks-server: stopped\n")


if __name__ == "__main__":
    main()
