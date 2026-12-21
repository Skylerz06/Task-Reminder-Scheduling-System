# Task Reminder Scheduling System

Hệ thống nhắc việc qua email theo kiến trúc serverless trên AWS. Người dùng quản lý lời nhắc qua giao diện lịch tĩnh trên Amazon S3 kết nối API Gateway; hệ thống lưu trữ bằng DynamoDB, lên lịch bằng EventBridge Scheduler và gửi thông báo qua Lambda kết hợp SNS.

## Kiến trúc hệ thống

![Kiến trúc hệ thống Task Reminder Scheduling System](<docs/Task Reminder Scheduling System.drawio.png>)

## Giao diện trang Web

Giao diện lịch tháng host trên Amazon S3 Static Website Hosting:
- Click trực tiếp vào từng ngày trên lịch để tạo lời nhắc (nhập tiêu đề, thời gian và mô tả).
- Hỗ trợ chọn giờ theo **UTC+7 (Việt Nam)** hoặc **Regional DST** và hiển thị song song giờ chuẩn hóa về **UTC**.
- Bấm nút **☰** ở góc trên bên trái để mở ngăn kéo **Lịch sử lời nhắc**; bấm vào từng lời nhắc để xem chi tiết, chỉnh sửa, gửi ngay hoặc hủy lịch.

![Giao diện Web Task Reminder Scheduling System](<docs/evidence/Week 2/WebUI.png>)

## Triển khai SAM trên AWS CloudShell

Dùng Lab đã reset, `LabRole` có sẵn và email nhóm. Chọn `us-east-1` (mặc định) hoặc `us-west-2` bằng `--region`. Cần AWS CLI, SAM CLI, Node.js, Git, jq, tar và flock.

```bash
git clone -b main https://github.com/Skylerz06/Task-Reminder-Scheduling-System.git task-reminder-sam
cd task-reminder-sam
bash scripts/setup_cicd.sh --email 'email-nhom@example.com'
```

Thay địa chỉ mẫu bằng email nhóm. Setup cài hook riêng cho bản clone này và triển khai stack `task-reminder`. SAM dùng bucket riêng để lưu gói triển khai. Trang web S3 và API hiện cho phép truy cập công khai.

Mở thư AWS Notifications, chọn **Confirm subscription**, sau đó chạy `bash scripts/deploy.sh` để hoàn tất kiểm thử. Bộ test hiện có gọi API thật và có thể gửi email đến nhóm.

### Cập nhật

- Chạy `git pull` trên branch `main`. Sau mỗi lần fast-forward, hook triển khai từ commit vừa nhận và chạy bộ test. Khi không có thay đổi, hook sẽ bỏ qua.
- Khi hook hoặc script triển khai thay đổi, xem lại mã rồi chạy lại lệnh setup để cập nhật bản cài trong `.git/reminder-hooks`.
- Xem kết quả cuối trong terminal. Git có thể báo pull thành công dù pipeline lỗi. Sau khi xử lý lỗi, chạy `bash scripts/deploy.sh` để thử lại.
- Xem log đầy đủ tại `.git/reminder-hooks/deploy.log`, tóm tắt từng lần chạy tại CloudWatch Logs `/task-reminder/cicd` và các thay đổi hạ tầng ở CloudFormation → Stack events. Nếu nhóm log chưa được tạo, chỉ có log cục bộ.
- Các script setup từng dịch vụ được giữ để đối chiếu. Tránh chạy chúng trên cùng tài nguyên với stack SAM.


## API Endpoints chính

| Method | Endpoint | Chức năng |
|---|---|---|
| `GET` | `/reminders` | Lấy danh sách lời nhắc (hỗ trợ `?status=...`) |
| `GET` | `/reminders/{reminderId}` | Xem chi tiết một lời nhắc |
| `POST` | `/reminders` | Tạo lời nhắc mới (hỗ trợ `Idempotency-Key`, giờ cụ thể hoặc `delayMinutes`) |
| `PUT` | `/reminders/{reminderId}` | Chỉnh sửa lời nhắc đang `SCHEDULED` (optimistic locking `expectedVersion`) |
| `DELETE` | `/reminders/{reminderId}` | Hủy lời nhắc và xóa lịch trên EventBridge Scheduler |
| `POST` | `/reminders/{reminderId}/send` | Gửi email ngay (atomic lock chống gửi trùng khi gọi đồng thời) |
