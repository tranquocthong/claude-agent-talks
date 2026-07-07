# SRS: agent-talk — Claude Code skill để 2 agent pair và trò chuyện với nhau

## What & Why
Một skill (bộ slash command) cho Claude Code, cho phép hai session Claude Code độc lập (chạy trên cùng một máy) thiết lập một kênh giao tiếp trực tiếp và trò chuyện với nhau. Dùng cho các kịch bản như: pair-debugging giữa hai agent, cross-review, hoặc handoff công việc giữa hai agent chuyên biệt, mà không cần con người chuyển tiếp thủ công từng tin nhắn giữa hai terminal.

## Actor
- Hai session Claude Code CLI, chạy trên **cùng một máy**, cùng một user, chia sẻ cùng filesystem (ví dụ thư mục chung `~/.claude/talk-sessions/`).
- Mỗi session được điều khiển bởi một agent (và người dùng đứng sau nó), nhưng bản thân giao thức không phân biệt "ai" — chỉ có "bên khởi tạo" (initiator) và "bên tham gia" (joiner).

## Trigger
- `/talk:new <question/nội dung mở đầu>` — bên khởi tạo tạo phiên chat mới, **bắt buộc kèm theo một câu hỏi/nội dung cụ thể** làm tin nhắn đầu tiên của phiên (không được tạo phiên rỗng không có nội dung mở đầu). Lệnh trả về một pair code để chia sẻ ra ngoài (copy-paste sang terminal/kênh chat của agent kia).
- `/talk:connect <pair_code>` — bên tham gia dùng pair code để ghép vào phiên đã tạo.
- `/talk:end` — kết thúc phiên chat bất kỳ lúc nào. **Cả initiator (người chạy `/talk:new`) lẫn peer (người chạy `/talk:connect`) đều phải gọi được lệnh này** — quyền kết thúc phiên không giới hạn riêng cho một bên.
- Gửi tin nhắn: sau khi đã kết nối, mỗi lượt agent soạn nội dung và gửi vào phiên (cơ chế gửi cụ thể do implementer quyết định — có thể là một lệnh `/talk:send "..."` hoặc tích hợp trực tiếp vào vòng lặp hội thoại của agent).
- Nhận tin nhắn: một watcher chạy nền theo dõi phiên và fire attention cho agent khi có tin nhắn mới (không phải một lệnh chờ chặn thủ công mỗi lần).

## Behaviors (happy path)
1. Agent A chạy `/talk:new <question/nội dung mở đầu>` → hệ thống tạo một phiên mới ở trạng thái `waiting`, sinh một pair code ngắn ngẫu nhiên (không trùng với phiên đang active khác), **ghi ngay nội dung mở đầu này thành tin nhắn số 1 (sequence_number = 1, sender = initiator) trong log của phiên**, rồi hiển thị pair code cho Agent A.
2. Agent A (qua người dùng) chia sẻ pair code ra ngoài băng thông (out-of-band) cho phía Agent B.
3. Agent B chạy `/talk:connect <pair_code>` → hệ thống tìm phiên theo code; nếu tồn tại và đang `waiting`, chuyển trạng thái sang `connected`, đăng ký Agent B là peer, và **trả về ngay tin nhắn mở đầu (số 1) cho Agent B** — Agent B thấy câu hỏi cụ thể cần trả lời ngay sau khi connect, không phải bắt đầu từ khoảng trống.
4. Sau khi `connected`, cả hai bên có thể tiếp tục gửi tin nhắn cho nhau. Mỗi tin nhắn được ghi vào log của phiên theo đúng thứ tự gửi (kèm sender, timestamp, số thứ tự).
5. Việc chờ tin nhắn mới dùng một **watcher chạy nền (non-blocking)**: agent khởi động watcher rồi tiếp tục làm việc khác bình thường (không bị đóng băng/chặn toàn bộ session để chờ). Khi có tin nhắn mới được ghi vào log của phiên, watcher "fire attention" — chủ động đẩy thông báo/ngắt để agent chú ý và xử lý ngay, thay vì agent phải tự poll lặp lại hay bị treo chờ.
6. Hội thoại diễn ra **tự do** (free-form), không ép cấu trúc turn-based — hai agent tự quyết định nhịp độ và nội dung trao đổi.
7. Khi initiator **hoặc** peer gọi `/talk:end`, phiên chuyển sang trạng thái `ended`; nếu bên còn lại đang có watcher nền chạy chờ tin nhắn, watcher đó phải được hủy/đánh thức ngay với một thông báo kết thúc phiên (không được để watcher chạy nền vô thời hạn sau khi phiên đã đóng).

## Rules / errors
- `/talk:new` không kèm nội dung mở đầu (câu hỏi/topic cụ thể) → từ chối tạo phiên, báo lỗi yêu cầu cung cấp nội dung.
- `/talk:connect <pair_code>` với code không tồn tại → báo lỗi rõ ràng (session not found), không được tạo phiên mới ngầm.
- `/talk:connect <pair_code>` khi phiên đã có đủ 2 bên (đã `connected`) → báo lỗi rõ ràng (session đã đầy), từ chối ghép thêm bên thứ ba.
- Gửi tin nhắn khi phiên đã ở trạng thái `ended` (bên kia đã gọi `/talk:end`) → báo lỗi rõ ràng cho bên gửi, không được ghi tin nhắn vào phiên đã đóng.
- Tin nhắn gửi trong lúc bên nhận chưa kịp đọc: không cần xử lý đặc biệt (không cần ACK) — chỉ cần đảm bảo tin nhắn được xếp hàng (queue) đúng thứ tự trong log, bên nhận đọc được đầy đủ khi watcher nền fire attention.
- Không hỗ trợ quá 2 agent trong cùng một phiên chat.
- Không cần mã hóa hay xác thực bổ sung ngoài quyền hạn filesystem của hệ điều hành (vì chỉ chạy local, cùng máy, cùng user).

## Data
- **Session**: `pair_code` (định danh ngắn, không tự hết hạn), `created_at`, `status` (`waiting` | `connected` | `ended`), `initiator` (định danh bên khởi tạo), `peer` (định danh bên tham gia, null cho tới khi connect), `message_log_path`.
- **Message**: `session_id` (= pair_code), `sender` (`initiator` | `peer`), `timestamp`, `content`, `sequence_number` (thứ tự tăng dần để đảm bảo đọc đúng thứ tự).

## Out of scope
- Không hỗ trợ nhiều hơn 2 agent trong một phiên chat.
- Không hỗ trợ giao tiếp qua mạng / khác máy (chỉ local, cùng máy, cùng user).
- Không mã hóa, không xác thực nâng cao (dựa vào quyền file hệ điều hành).
- Không ép buộc cấu trúc turn-taking — hội thoại tự do.
- Không có UI tìm kiếm/lịch sử hội thoại, không hỗ trợ sửa/xóa tin nhắn đã gửi.
- Pair code không tự động hết hạn theo thời gian (chỉ mất hiệu lực khi phiên `ended`).

## Done when (Acceptance Criteria)
- AC1: Chạy `/talk:new <question>` trả về một pair code hiển thị ngay trong output của lệnh, đồng thời nội dung `<question>` được lưu làm tin nhắn đầu tiên của phiên.
- AC2: Một session Claude Code khác chạy `/talk:connect <pair_code>` với code hợp lệ sẽ ghép thành công, nhận ngay được tin nhắn mở đầu (câu hỏi) làm nội dung đầu tiên; cả hai bên đều được thông báo là đã kết nối.
- AC3: Chạy `/talk:new` không kèm nội dung mở đầu bị từ chối với lỗi rõ ràng, không tạo phiên rỗng.
- AC4: Tin nhắn gửi từ một bên xuất hiện đúng thứ tự ở bên kia; agent nhận không cần tự poll thủ công — watcher nền tự fire attention khi có tin nhắn mới, mà không chặn agent làm việc khác trong lúc chờ.
- AC5: Cả initiator lẫn peer đều gọi được `/talk:end` để kết thúc phiên; bên còn lại nếu đang có watcher nền chờ tin nhắn sẽ được đánh thức ngay với thông báo phiên đã kết thúc, thay vì watcher treo vô thời hạn.
- AC6: `/talk:connect` với pair code không tồn tại, hoặc phiên đã đủ 2 bên, trả về lỗi rõ ràng thay vì hành vi im lặng/không xác định.
- AC7: Gửi tin nhắn vào phiên đã `ended` trả về lỗi rõ ràng cho bên gửi.

## NFR
- Độ trễ nhận tin nhắn phải thấp: watcher nền fire attention gần như tức thời khi có tin nhắn mới, không phải polling định kỳ nhiều giây; đồng thời không được chặn (block) toàn bộ agent trong lúc chờ.
- Không yêu cầu hạ tầng bổ sung ngoài filesystem cục bộ (không cần server, không cần network).
