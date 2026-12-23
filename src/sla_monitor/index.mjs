import { DynamoDBClient, ScanCommand, UpdateItemCommand } from "@aws-sdk/client-dynamodb";
import { CloudWatchClient, PutMetricDataCommand } from "@aws-sdk/client-cloudwatch";
import { SNSClient, PublishCommand } from "@aws-sdk/client-sns";

const db = new DynamoDBClient({});
const cloudwatch = new CloudWatchClient({});
const sns = new SNSClient({ maxAttempts: 3 });

const tableName = process.env.TABLE_NAME;
const alertTopicArn = process.env.ALERT_TOPIC_ARN;
const metricNamespace = process.env.METRIC_NAMESPACE || "TaskReminder";
const thresholdMinutes = Math.max(1, Number(process.env.OVERDUE_THRESHOLD_MINUTES || 5));

const OVERDUE_ELIGIBLE_VALUES = {
  ":creating": { S: "CREATING" },
  ":scheduled": { S: "SCHEDULED" },
  ":unknown": { S: "SCHEDULE_UNKNOWN" },
  ":sending": { S: "SENDING" },
  ":failed": { S: "PUBLISH_FAILED" },
};

async function scanOverdueReminders(cutoffIso, nowMs) {
  const overdue = [];
  let exclusiveStartKey;

  do {
    const res = await db.send(new ScanCommand({
      TableName: tableName,
      FilterExpression:
        "#status IN (:creating, :scheduled, :unknown, :sending, :failed) " +
        "AND attribute_exists(scheduledAtUtc) AND scheduledAtUtc <= :cutoff",
      ExpressionAttributeNames: { "#status": "status" },
      ExpressionAttributeValues: {
        ...OVERDUE_ELIGIBLE_VALUES,
        ":cutoff": { S: cutoffIso },
      },
      ProjectionExpression: "reminderId, subject, #status, scheduledAtUtc, overdueAlertedAt, lastError, userId",
      ExclusiveStartKey: exclusiveStartKey,
    }));

    for (const item of res.Items ?? []) {
      const dueStr = item.scheduledAtUtc?.S;
      const dueMs = Date.parse(dueStr);
      if (Number.isNaN(dueMs)) continue;
      const overdueMinutes = Math.max(1, Math.floor((nowMs - dueMs) / 60_000));
      overdue.push({
        reminderId: item.reminderId?.S,
        subject: item.subject?.S ?? "(No title)",
        status: item.status?.S ?? "UNKNOWN",
        scheduledAtUtc: dueStr,
        overdueMinutes,
        alreadyAlerted: Boolean(item.overdueAlertedAt?.S),
        lastError: item.lastError?.S ?? null,
      });
    }

    exclusiveStartKey = res.LastEvaluatedKey;
  } while (exclusiveStartKey);

  overdue.sort((a, b) => b.overdueMinutes - a.overdueMinutes);
  return overdue;
}

async function publishMetrics(overdueCount, maxOverdueMinutes, now) {
  await cloudwatch.send(new PutMetricDataCommand({
    Namespace: metricNamespace,
    MetricData: [
      {
        MetricName: "OverdueReminders",
        Value: overdueCount,
        Unit: "Count",
        Timestamp: now,
      },
      {
        MetricName: "MaxOverdueMinutes",
        Value: maxOverdueMinutes,
        Unit: "None",
        Timestamp: now,
      },
    ],
  }));
}

async function claimAlertFlag(reminderId, nowIso) {
  try {
    await db.send(new UpdateItemCommand({
      TableName: tableName,
      Key: { reminderId: { S: reminderId } },
      UpdateExpression: "SET overdueAlertedAt = :now",
      ConditionExpression:
        "attribute_exists(reminderId) AND attribute_not_exists(overdueAlertedAt) " +
        "AND #status IN (:creating, :scheduled, :unknown, :sending, :failed)",
      ExpressionAttributeNames: { "#status": "status" },
      ExpressionAttributeValues: {
        ...OVERDUE_ELIGIBLE_VALUES,
        ":now": { S: nowIso },
      },
    }));
    return true;
  } catch (err) {
    if (err.name === "ConditionalCheckFailedException") return false;
    throw err;
  }
}

async function releaseAlertFlags(items) {
  for (const item of items) {
    try {
      await db.send(new UpdateItemCommand({
        TableName: tableName,
        Key: { reminderId: { S: item.reminderId } },
        UpdateExpression: "REMOVE overdueAlertedAt",
        ConditionExpression: "attribute_exists(reminderId)",
      }));
    } catch (err) {
      console.error({ operation: "RollbackAlertFlag", reminderId: item.reminderId, error: err.name });
    }
  }
}

function buildAlertMessage(newlyAlerted, totalOverdue, checkedAt) {
  const shown = newlyAlerted.slice(0, 20);
  const lines = [
    `[Task Reminder SLA Alert] Phát hiện ${newlyAlerted.length} reminder quá hạn mới (tổng đang quá hạn: ${totalOverdue}).`,
    `Ngưỡng SLA: > ${thresholdMinutes} phút | Thời điểm kiểm tra (UTC): ${checkedAt}`,
    "",
    "Danh sách reminder quá hạn mới phát hiện:",
  ];

  for (const item of shown) {
    lines.push(
      `- ID: ${item.reminderId}`,
      `  Tiêu đề: ${item.subject}`,
      `  Trạng thái: ${item.status} | Giờ hẹn (UTC): ${item.scheduledAtUtc} | Quá hạn: ${item.overdueMinutes} phút`,
      ...(item.lastError ? [`  Lỗi gần nhất: ${item.lastError}`] : []),
    );
  }

  if (newlyAlerted.length > shown.length) {
    lines.push("", `... và ${newlyAlerted.length - shown.length} reminder khác (xem chi tiết trên CloudWatch Logs).`);
  }

  lines.push(
    "",
    "Kiểm tra chi tiết tại DynamoDB (task-reminder-db) và CloudWatch Logs (/aws/lambda/task-reminder-sla-monitor).",
  );
  return lines.join("\n");
}

export async function handler(event) {
  if (event && event.simulateError === true) {
    throw new Error("Simulated SLA monitor error for alarm verification.");
  }
  if (!tableName) throw new Error("Missing TABLE_NAME environment variable.");

  const now = new Date();
  const nowMs = now.getTime();
  const nowIso = now.toISOString();
  const cutoffIso = new Date(nowMs - thresholdMinutes * 60_000).toISOString();

  const overdueItems = await scanOverdueReminders(cutoffIso, nowMs);
  const maxOverdueMinutes = overdueItems.length > 0 ? overdueItems[0].overdueMinutes : 0;

  await publishMetrics(overdueItems.length, maxOverdueMinutes, now);

  const newlyAlerted = [];
  for (const item of overdueItems) {
    if (item.alreadyAlerted) continue;
    const claimed = await claimAlertFlag(item.reminderId, nowIso);
    if (claimed) newlyAlerted.push(item);
  }

  let snsMessageId = null;
  if (newlyAlerted.length > 0 && alertTopicArn) {
    const subject = `[ALERT] ${newlyAlerted.length} Task Reminder overdue (>${thresholdMinutes}m)`.slice(0, 99);
    const message = buildAlertMessage(newlyAlerted, overdueItems.length, nowIso);
    try {
      const published = await sns.send(new PublishCommand({
        TopicArn: alertTopicArn,
        Subject: subject,
        Message: message,
      }));
      snsMessageId = published.MessageId;
    } catch (error) {
      console.error({
        operation: "PublishOverdueAlert",
        newlyAlertedCount: newlyAlerted.length,
        error: error.name,
      });
      await releaseAlertFlags(newlyAlerted);
      throw error;
    }
  }

  const summary = {
    operation: "SlaMonitor",
    checkedAt: nowIso,
    thresholdMinutes,
    overdueCount: overdueItems.length,
    newlyAlertedCount: newlyAlerted.length,
    maxOverdueMinutes,
    snsMessageId,
  };

  if (overdueItems.length > 0) {
    console.warn({
      ...summary,
      overdueReminderIds: overdueItems.slice(0, 20).map((item) => item.reminderId),
    });
  } else {
    console.info(summary);
  }

  return summary;
}
