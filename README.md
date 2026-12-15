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

## Chạy trên AWS CloudShell

Sử dụng `LabRole` có sẵn trong AWS Academy Learner Lab, email nhóm và region mặc định `us-east-1` (hoặc `us-west-2`).
CloudShell cần các công cụ: `aws`, `jq`, `zip`, `openssl` và `node` (cho bước kiểm thử).

### 1. Clone repo, tạo DynamoDB và SNS

```bash
git clone https://github.com/Skylerz06/Task-Reminder-Scheduling-System.git
cd Task-Reminder-Scheduling-System

GROUP_EMAIL="email-nhom@example.com"
bash scripts/setup_dynamodb.sh
bash scripts/setup_sns.sh --email "$GROUP_EMAIL"
```

Mở hộp thư email từ **AWS Notifications** và bấm **Confirm subscription** trước khi tiếp tục.

### 2. Deploy Lambda, EventBridge Scheduler, API Gateway và Web S3

```bash
bash scripts/setup_lambda.sh --email "$GROUP_EMAIL"
bash scripts/setup_scheduler.sh --email "$GROUP_EMAIL"
bash scripts/setup_apigateway.sh
bash scripts/setup_web_s3.sh
```

Sau khi chạy xong `scripts/setup_web_s3.sh`, mở đường dẫn **S3 Website URL** được in ra trên terminal để sử dụng trang web.


## Tạo reminder nhanh qua CLI

```bash
bash scripts/setup_scheduler.sh \
  --email "$GROUP_EMAIL" \
  --subject "Nhắc nộp bài" \
  --message "Nộp báo cáo Cloud Computing." \
  --delay-minutes 1
```

## API Endpoints chính

| Method | Endpoint | Chức năng |
|---|---|---|
| `GET` | `/reminders` | Lấy danh sách lời nhắc (hỗ trợ `?status=...`) |
| `GET` | `/reminders/{reminderId}` | Xem chi tiết một lời nhắc |
| `POST` | `/reminders` | Tạo lời nhắc mới (hỗ trợ `Idempotency-Key`, giờ cụ thể hoặc `delayMinutes`) |
| `PUT` | `/reminders/{reminderId}` | Chỉnh sửa lời nhắc đang `SCHEDULED` (optimistic locking `expectedVersion`) |
| `DELETE` | `/reminders/{reminderId}` | Hủy lời nhắc và xóa lịch trên EventBridge Scheduler |
| `POST` | `/reminders/{reminderId}/send` | Gửi email ngay (atomic lock chống gửi trùng khi gọi đồng thời) |

## Lưu ý

- Mỗi lần chạy `setup_scheduler.sh` tạo một reminder mới với tên lịch `task-reminder-job-<reminderId>`.
- Nếu bỏ `--subject` hoặc `--message`, trường tương ứng dùng nội dung mặc định kèm thông tin reminder.
- Mặc định dùng region `us-east-1`, prefix `task-reminder`. Nếu đổi `--region` hoặc `--prefix`, truyền cùng giá trị cho tất cả các script.
- Tài nguyên được giữ lại sau khi chạy; các script không tự cleanup.
