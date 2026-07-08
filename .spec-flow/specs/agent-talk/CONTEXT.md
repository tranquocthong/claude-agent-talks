# CONTEXT.md — agent-talk: Locked Decisions

Tài liệu này tóm tắt các quyết định thiết kế đã được khóa từ SRS ("Done when" ACs và phần "Behaviors"). Mọi thay đổi đối với các ràng buộc dưới đây phải đi kèm revision SRS trước khi sửa SD.

## Quyết định khóa

- **Local-only, same-machine:** Giao thức chỉ hoạt động trên cùng một máy, cùng một OS user, chia sẻ filesystem. Không hỗ trợ giao tiếp qua mạng hoặc giữa các máy khác nhau.

- **Filesystem-backed:** Toàn bộ trạng thái phiên và tin nhắn được lưu trên filesystem cục bộ (`~/.claude/talk-sessions/<pair_code>/session.json` + `messages.log`). Không dùng database, message broker, hay in-memory store chia sẻ.

- **Giao thức 1:1 cứng:** Mỗi phiên chat chỉ có đúng 2 bên — initiator và peer. Bên thứ ba bị từ chối tường minh (ERR_TALK_SESSION_FULL). Không có group chat.

- **Không mã hóa:** Nội dung phiên không được mã hóa; kiểm soát truy cập duy nhất là quyền file của hệ điều hành. Đây là quyết định có chủ đích từ SRS, không phải bỏ sót.

- **Pair code không hết hạn theo thời gian:** Pair code chỉ vô hiệu khi phiên chuyển sang `ended`, không có TTL tự động. Dọn dẹp phiên abandoned là trách nhiệm của GC thủ công nếu cần.

- **Nội dung mở đầu bắt buộc:** `/talk:new` phải kèm `<question>` cụ thể; không cho phép tạo phiên rỗng. Câu hỏi này được ghi làm tin nhắn đầu tiên (seq=1) ngay lúc tạo phiên.

- **Symmetric /talk:end:** Cả initiator lẫn peer đều có quyền kết thúc phiên bằng `/talk:end`. Không giới hạn quyền end chỉ cho một bên.

- **Watcher non-blocking với fire-attention:** Watcher chạy nền không chặn agent; khi có tin nhắn mới hoặc phiên kết thúc (sentinel row), watcher chủ động fire attention thay vì để agent poll thủ công. Watcher tự hủy sau khi phát hiện sentinel.

- **Hội thoại tự do (free-form):** Hệ thống không ép cấu trúc turn-taking. Cả hai bên ghi tin nhắn bất kỳ lúc nào; `sequence_number` đảm bảo thứ tự đọc đúng.
