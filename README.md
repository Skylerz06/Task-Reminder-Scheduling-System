# Task Reminder Scheduling System

Hệ thống nhắc việc qua email theo kiến trúc serverless trên AWS. Người dùng quản lý lời nhắc qua giao diện lịch tĩnh trên Amazon S3 kết nối API Gateway; hệ thống lưu trữ bằng DynamoDB, lên lịch bằng EventBridge Scheduler và gửi thông báo qua Lambda kết hợp SNS.

## Kiến trúc hệ thống

![Kiến trúc hệ thống Task Reminder Scheduling System](<docs/Task Reminder Scheduling System.drawio.png>)

## Giao diện trang Web

Mở `WebsiteUrl` của S3. Đăng ký bằng username, email và mật khẩu trên Cognito Managed Login. Đăng nhập bằng username và mật khẩu. Mỗi tài khoản có lịch riêng, kể cả khi dùng chung email.

- Sau khi xác minh tài khoản, mở thư **AWS Notifications** và chọn **Confirm subscription** nếu email chưa đăng ký SNS. Có thể kiểm tra trạng thái và yêu cầu gửi lại trên giao diện.
- Khi hủy nhận qua liên kết trong email AWS, lịch đã tạo vẫn được giữ. Nếu đến hạn mà email chưa đăng ký lại, lời nhắc sẽ được bỏ qua.
- Click trực tiếp vào từng ngày trên lịch để tạo lời nhắc (nhập tiêu đề, thời gian và mô tả).
- Hỗ trợ chọn giờ theo **UTC+7 (Việt Nam)** hoặc **Regional DST** và hiển thị song song giờ chuẩn hóa về **UTC**.
- Bấm nút **☰** ở góc trên bên trái để mở ngăn kéo **Lịch sử lời nhắc**; bấm vào từng lời nhắc để xem chi tiết, chỉnh sửa, gửi ngay hoặc hủy lịch.

![Giao diện Web Task Reminder Scheduling System](<docs/evidence/Week 2/WebUI.png>)

## Triển khai SAM trên AWS CloudShell

Dùng Learner Lab, `LabRole` có sẵn và email nhóm. Chọn `us-east-1` (mặc định) hoặc `us-west-2` bằng `--region`. Cần AWS CLI, SAM CLI, Node.js, Git, jq, curl, tar và flock.

```bash
git clone https://github.com/Skylerz06/Task-Reminder-Scheduling-System.git
cd Task-Reminder-Scheduling-System
bash scripts/setup_cicd.sh --email 'email-nhom@example.com'
```

Thay địa chỉ mẫu `email-nhom@example.com` bằng email nhóm.

Pipeline tạo tài khoản Cognito `cicd-test-user` trong lần đầu. Mỗi lần triển khai, script tự đặt mật khẩu ngẫu nhiên, đăng nhập và dùng access token để chạy test qua API Gateway. Nếu tài khoản đã bị vô hiệu hóa hoặc email đã xác minh khác với `--email`, script dừng trước khi đổi mật khẩu.

Nếu chưa đăng ký topic với địa chỉ đã nhập, pipeline sẽ yêu cầu xác nhận tối đa 5 phút. Nếu quá thời gian và bị tạm dừng, xác nhận trong thư AWS rồi chạy `bash scripts/deploy.sh`.

### Quản lý tài khoản

Trong DynamoDB → `task-reminder-whitelist`, thêm email nhóm (String `email`) và Boolean `enabled=true`. Pipeline thêm email CI/CD một lần khi khởi tạo bảng. Giữ nguyên bản ghi `#seed` để tránh tự thêm lại email đã xóa. Whitelist chỉ áp dụng khi đăng ký tài khoản mới.

Khi kiểm tra trên Lab, [Bộ lọc SNS](https://docs.aws.amazon.com/sns/latest/dg/sns-subscription-filter-policies.html) có thể mất tới 15 phút để cập nhật.


### Cập nhật

- Chạy `git pull` trên branch `main`. Sau mỗi lần fast-forward, hook triển khai từ commit vừa nhận và chạy bộ test. Khi không có thay đổi, hook sẽ bỏ qua.
- Sau mỗi lần chạy, mở CloudWatch Logs → `/task-reminder/cicd` → `deploy-<commit>-<UTC>`. Mở rộng từng dòng `CI/CD` để xem output và lỗi của bước đó. Nếu lần triển khai đầu tiên thất bại trước khi tạo log group hoặc CloudWatch không nhận được log, xem trực tiếp trong terminal.
- Sau khi xử lý lỗi, pull commit mới hoặc chạy `bash scripts/deploy.sh` để thử lại.
- Các script setup từng dịch vụ được giữ để đối chiếu. Không chạy chúng trên cùng tài nguyên với stack SAM.


## Giám sát Lambda, SNS và phát hiện Reminder quá hạn (SLA Monitor)

CloudWatch Logs lưu log JSON của các Lambda trong `/aws/lambda/task-reminder-{auth,create,sender,sla-monitor}` mặc định 7 ngày. Auth chỉ ghi log. EventBridge Rule `task-reminder-sla-check` chạy định kỳ mỗi **5 phút** gọi Lambda `task-reminder-sla-monitor` để quét các reminder chưa gửi xong (`CREATING`, `SCHEDULED`, `SCHEDULE_UNKNOWN`, `SENDING`, `PUBLISH_FAILED`) quá hạn `> 5 phút`, đẩy metric `OverdueReminders` / `MaxOverdueMinutes` (namespace `TaskReminder`) lên CloudWatch và gửi email cảnh báo chi tiết qua SNS topic `task-reminder-alert` (đánh dấu `overdueAlertedAt` để mỗi reminder quá hạn chỉ gửi cảnh báo chi tiết đúng 1 lần, tránh spam).

Sáu alarm dưới đây gửi cảnh báo qua `task-reminder-alert` khi vượt ngưỡng (khoảng thời gian thiếu dữ liệu được coi là không vượt ngưỡng):

| Alarm | Điều kiện |
|---|---|
| `task-reminder-create-errors` | Lambda Create gặp lỗi thực thi hoặc timeout |
| `task-reminder-sender-errors` | Lambda Sender gặp lỗi thực thi hoặc timeout |
| `task-reminder-sla-monitor-errors` | Lambda SLA Monitor gặp lỗi thực thi hoặc timeout |
| `task-reminder-publish-failures` | Metric Filter đếm log `PublishReminder` có trạng thái `PUBLISH_FAILED` sau khi SDK kết thúc các lần thử |
| `task-reminder-sns-failures` | SNS ghi nhận `NumberOfNotificationsFailed` trên topic nhắc việc |
| `task-reminder-overdue-reminders` | Custom metric `TaskReminder/OverdueReminders >= 1` trong chu kỳ 5 phút (reminder quá hạn > 5 phút) |

### Thử alarm thủ công trên CloudShell

Sau khi xác nhận subscription cảnh báo, chọn **một** lệnh khi alarm tương ứng đang ở `OK`. Mỗi lần chuyển sang `ALARM` sẽ gửi email cảnh báo đến địa chỉ đã đăng ký.

```bash
bash tests/test_alarm.sh overdue      # Tạo bản ghi quá hạn 10 phút, chạy SLA Monitor gửi email + kích hoạt alarm, rồi tự dọn sạch
bash tests/test_alarm.sh sla-monitor  # Tạo lỗi thực thi Lambda SLA Monitor
bash tests/test_alarm.sh sender       # Tạo lỗi thực thi Lambda Sender
bash tests/test_alarm.sh create       # Tạo lỗi thực thi Lambda Create
bash tests/test_alarm.sh publish      # Mô phỏng trạng thái alarm PublishFailures
bash tests/test_alarm.sh sns          # Mô phỏng trạng thái alarm giao thư
```

Script dùng region hiện tại của CloudShell. Có thể truyền region ở cuối lệnh, ví dụ `bash tests/test_alarm.sh overdue us-west-2`.

- `overdue` chèn 1 bản ghi giả lập quá hạn 10 phút vào DynamoDB, gọi trực tiếp `task-reminder-sla-monitor` để xác minh phát hiện quá hạn + gửi email chi tiết qua `task-reminder-alert` + đẩy metric `OverdueReminders=1`, sau đó tự xóa bản ghi giả lập ngay lập tức.
- `sender`, `create` và `sla-monitor` gọi trực tiếp Lambda để tạo lỗi thực thi và chờ CloudWatch đánh giá metric `Errors`.
- `publish` và `sns` dùng `SetAlarmState` để thử đường gửi cảnh báo. Hai lệnh này không tạo lỗi SNS hay kiểm tra Metric Filter.

## Kiểm thử tải cao (≥ 20 reminders) & xuất 1 file output kiểm thử đầy đủ

Để chạy toàn bộ các bộ kiểm thử (kiểm tra cú pháp, API/DST/idempotency/concurrency, phát hiện quá hạn SLA Monitor, và kiểm thử tải cao 20 reminders trải đều nhiều giờ kèm thống kê độ trễ giao hàng) và xuất ra **duy nhất 1 file output** `docs/evidence/test-output.txt`:

```bash
bash tests/run_full_verification.sh --count 20 --spread-minutes 120 --output docs/evidence/test-output.txt
```

- Script tự đăng nhập Cognito (`cicd-test-user`), tự làm mới `AccessToken` bằng `RefreshToken` cho các phiên chạy kéo dài > 1 giờ, che toàn bộ token/mật khẩu (`[REDACTED]`), và lưu trạng thái vào `/tmp/` để hỗ trợ `--resume <state-file>` nếu CloudShell bị ngắt kết nối giữa chừng.
- Có thể điều chỉnh khung thời gian bằng `--spread-minutes` (mặc định `120` phút = 2 giờ) hoặc chạy riêng bài test scale bằng `tests/test_scale_latency.mjs`.

## API Endpoints chính

| Method | Endpoint | Chức năng |
|---|---|---|
| `GET` | `/subscription` | Xem trạng thái nhận email của tài khoản |
| `POST` | `/subscription` | Yêu cầu đăng ký hoặc gửi lại xác nhận SNS |
| `GET` | `/reminders` | Lấy danh sách lời nhắc (hỗ trợ `?status=...`) |
| `GET` | `/reminders/{reminderId}` | Xem chi tiết một lời nhắc |
| `POST` | `/reminders` | Tạo lời nhắc mới (hỗ trợ `Idempotency-Key`, giờ cụ thể hoặc `delayMinutes`) |
| `PUT` | `/reminders/{reminderId}` | Chỉnh sửa lời nhắc đang `SCHEDULED` (optimistic locking `expectedVersion`) |
| `DELETE` | `/reminders/{reminderId}` | Hủy lời nhắc và xóa lịch trên EventBridge Scheduler |
| `POST` | `/reminders/{reminderId}/send` | Gửi email ngay (atomic lock chống gửi trùng khi gọi đồng thời) |
