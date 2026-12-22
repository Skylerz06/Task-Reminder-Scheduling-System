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

Dùng Lab đã reset, `LabRole` có sẵn và email nhóm. Chọn `us-east-1` (mặc định) hoặc `us-west-2` bằng `--region`. Cần AWS CLI, SAM CLI, Node.js, Git, jq, curl, tar và flock.

```bash
git clone https://github.com/Skylerz06/Task-Reminder-Scheduling-System.git
cd Task-Reminder-Scheduling-System
bash scripts/setup_cicd.sh --email 'email-nhom@example.com'
```

Thay địa chỉ mẫu `email-nhom@example.com` bằng email nhóm.

Pipeline tạo tài khoản Cognito `cicd-test-user` trong lần đầu. Mỗi lần triển khai, script tự đặt mật khẩu ngẫu nhiên, đăng nhập và dùng access token để chạy test qua API Gateway. CloudShell cần quyền `AdminGetUser`, `AdminCreateUser` và `AdminSetUserPassword`. Nếu tài khoản đã bị vô hiệu hóa hoặc email đã xác minh khác với `--email`, script dừng trước khi đổi mật khẩu.

Các tài khoản cùng email dùng chung đăng ký SNS. Nếu chưa đăng ký, pipeline yêu cầu xác nhận và kiểm tra mỗi 10 giây trong tối đa 5 phút. Nếu log báo `PAUSED`, xác nhận trong thư AWS rồi chạy `bash scripts/deploy.sh`. Bộ test có thể gửi email thật.

### Quản lý tài khoản

Trong DynamoDB → `task-reminder-whitelist`, thêm email nhóm (String `email`) và Boolean `enabled=true`. Pipeline thêm email CI/CD một lần khi khởi tạo bảng. Giữ nguyên bản ghi `#seed` để tránh tự thêm lại email đã xóa. Whitelist chỉ áp dụng khi đăng ký tài khoản mới.

Khi kiểm tra trên Lab, [Bộ lọc SNS](https://docs.aws.amazon.com/sns/latest/dg/sns-subscription-filter-policies.html) có thể mất tới 15 phút để cập nhật.


### Cập nhật

- Chạy `git pull` trên branch `main`. Sau mỗi lần fast-forward, hook triển khai từ commit vừa nhận và chạy bộ test. Khi không có thay đổi, hook sẽ bỏ qua.
- Khi hook hoặc script triển khai thay đổi, xem lại mã rồi chạy lại lệnh setup để cập nhật bản cài trong `.git/reminder-hooks`.
- Xem kết quả cuối trong terminal. Git có thể báo pull thành công dù pipeline lỗi. Sau khi xử lý lỗi, chạy `bash scripts/deploy.sh` để thử lại.
- Xem log đầy đủ tại `.git/reminder-hooks/deploy.log`, tóm tắt từng lần chạy tại CloudWatch Logs `/task-reminder/cicd` và các thay đổi hạ tầng ở CloudFormation → Stack events. Nếu nhóm log chưa được tạo, chỉ có log cục bộ.
- Các script setup từng dịch vụ được giữ để đối chiếu. Tránh chạy chúng trên cùng tài nguyên với stack SAM.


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
