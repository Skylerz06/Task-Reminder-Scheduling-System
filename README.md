# Task Reminder Scheduling System

Hệ thống nhắc việc qua email theo kiến trúc serverless trên AWS. Người dùng tạo lời nhắc với nội dung và thời gian mong muốn; hệ thống lưu trữ thông tin bằng DynamoDB, lên lịch bằng EventBridge Scheduler và gửi thông báo qua Lambda kết hợp SNS.


![c:\Users\MSI GAMING\Downloads\Task Reminder Scheduling System.drawio.png](<docs/Task Reminder Scheduling System.drawio.png>)

## Chạy trên CloudShell

Sử dụng LabRole có sẵn, email và dùng region `us-east-1`.
CloudShell cần AWS CLI, jq, zip và OpenSSL.

```bash
git clone https://github.com/Skylerz06/Task-Reminder-Scheduling-System.git
cd Task-Reminder-Scheduling-System

GROUP_EMAIL="email-nhom@example.com"
bash scripts/setup_dynamodb.sh
bash scripts/setup_sns.sh --email "$GROUP_EMAIL"
```

Mở email từ SNS và xác nhận subscription trước khi tiếp tục:

```bash
bash scripts/setup_lambda.sh --email "$GROUP_EMAIL"
bash scripts/setup_scheduler.sh --email "$GROUP_EMAIL"
```

## Tạo reminder với nội dung riêng

```bash
bash scripts/setup_scheduler.sh \
  --email "$GROUP_EMAIL" \
  --subject "Nhắc nộp bài" \
  --message "Nộp báo cáo Cloud Computing." \
  --delay-minutes 1
```

- Mỗi lần chạy script Scheduler tạo một reminder mới, với lịch `task-reminder-job-<reminderId>`.
- Nếu bỏ `--subject` hoặc `--message`, trường tương ứng dùng nội dung mặc định kèm thông tin reminder.
- Độ trễ mặc định là 1 phút, làm tròn lên mốc phút kế tiếp.
- Mặc định dùng `us-east-1`, prefix `task-reminder`. Nếu đổi `--region` hoặc `--prefix`, dùng cùng giá trị cho các script.
- Tài nguyên được giữ lại sau khi chạy; các script không tự cleanup.
