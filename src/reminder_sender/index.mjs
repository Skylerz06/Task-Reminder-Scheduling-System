import { DynamoDBClient, GetItemCommand, UpdateItemCommand } from "@aws-sdk/client-dynamodb";
import { SNSClient, PublishCommand } from "@aws-sdk/client-sns";
import { identity, isSubscribed } from "../common/subscription.mjs";

const db = new DynamoDBClient({});
// Standard retry mode in AWS SDK v3 uses exponential backoff with jitter
const sns = new SNSClient({ maxAttempts: 3 });
const tableName = process.env.TABLE_NAME;
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[45][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const LOCK_LEASE_MS = 60 * 1000;

class HttpError extends Error {
  constructor(statusCode, message, extra = {}) {
    super(message);
    this.statusCode = statusCode;
    this.extra = extra;
  }
}

function jsonResponse(statusCode, payload) {
  return {
    statusCode,
    headers: { "content-type": "application/json; charset=utf-8" },
    body: JSON.stringify(payload),
  };
}

function extractReminderId(event, isHttp) {
  if (!isHttp) return event?.reminderId;
  if (event.pathParameters?.reminderId) return event.pathParameters.reminderId;
  if (event.body) {
    const raw = event.isBase64Encoded
      ? Buffer.from(event.body, "base64").toString("utf8")
      : event.body;
    try {
      return JSON.parse(raw)?.reminderId;
    } catch {
      throw new HttpError(400, "Request body must be valid JSON.");
    }
  }
  return undefined;
}

async function claimForSending(reminderId, lockOwner) {
  const nowMs = Date.now();
  const nowIso = new Date(nowMs).toISOString();
  const expiresMs = nowMs + LOCK_LEASE_MS;

  try {
    const claimed = await db.send(new UpdateItemCommand({
      TableName: tableName,
      Key: { reminderId: { S: reminderId } },
      UpdateExpression:
        "SET #status = :sending, sendingStartedAt = :now, lockOwner = :reqId, lockExpiresAt = :expires, " +
        "attemptCount = if_not_exists(attemptCount, :zero) + :one REMOVE lastError",
      ConditionExpression:
        "attribute_exists(reminderId) AND " +
        "(#status IN (:creating, :scheduled, :unknown, :failed) OR (#status = :sending AND lockExpiresAt < :nowMs))",
      ExpressionAttributeNames: { "#status": "status" },
      ExpressionAttributeValues: {
        ":sending": { S: "SENDING" },
        ":now": { S: nowIso },
        ":nowMs": { N: String(nowMs) },
        ":expires": { N: String(expiresMs) },
        ":reqId": { S: lockOwner },
        ":zero": { N: "0" },
        ":one": { N: "1" },
        ":creating": { S: "CREATING" },
        ":scheduled": { S: "SCHEDULED" },
        ":unknown": { S: "SCHEDULE_UNKNOWN" },
        ":failed": { S: "PUBLISH_FAILED" },
      },
      ReturnValues: "ALL_NEW",
    }));
    return { claimed: true, item: claimed.Attributes };
  } catch (err) {
    if (err.name !== "ConditionalCheckFailedException") throw err;
    const current = await db.send(new GetItemCommand({
      TableName: tableName,
      Key: { reminderId: { S: reminderId } },
      ConsistentRead: true,
    }));
    return { claimed: false, item: current.Item || null };
  }
}

async function sendReminder(reminderId, context, isHttp, user) {
  if (typeof reminderId !== "string" || !UUID_PATTERN.test(reminderId)) {
    throw new HttpError(400, "Expected a valid reminderId UUID.");
  }

  const current = await db.send(new GetItemCommand({
    TableName: tableName, Key: { reminderId: { S: reminderId } }, ConsistentRead: true,
  }));
  if (!current.Item || (isHttp && current.Item.userId?.S !== user.userId)) {
    throw new HttpError(404, "Reminder not found: " + reminderId);
  }
  const recipientKey = current.Item.recipientKey?.S;
  if (!recipientKey) throw new Error("Reminder has no recipient key.");
  if (!await isSubscribed(recipientKey)) {
    if (isHttp) throw new HttpError(409, "Email subscription is not confirmed.");
    try {
      await db.send(new UpdateItemCommand({
        TableName: tableName, Key: { reminderId: { S: reminderId } },
        UpdateExpression: "SET #status = :skipped, updatedAt = :now",
        ConditionExpression: "#status = :scheduled",
        ExpressionAttributeNames: { "#status": "status" },
        ExpressionAttributeValues: {
          ":skipped": { S: "SKIPPED_UNSUBSCRIBED" },
          ":scheduled": { S: "SCHEDULED" },
          ":now": { S: new Date().toISOString() },
        },
      }));
      return { reminderId, status: "SKIPPED_UNSUBSCRIBED", skipped: true };
    } catch (error) {
      if (error.name !== "ConditionalCheckFailedException") throw error;
      return { reminderId, skipped: true, reason: "STATE_CHANGED" };
    }
  }
  const lockOwner = context.awsRequestId || ("req-" + Date.now());
  const { claimed, item } = await claimForSending(reminderId, lockOwner);

  if (!claimed) {
    if (!item || item.recordType?.S === "IDEMPOTENCY") {
      throw new HttpError(404, "Reminder not found: " + reminderId);
    }
    const status = item.status?.S;
    if (status === "PUBLISHED") {
      return {
        reminderId,
        status: "PUBLISHED",
        skipped: true,
        reason: "ALREADY_PUBLISHED",
        snsMessageId: item.snsMessageId?.S ?? null,
      };
    }
    if (status === "SENDING") {
      if (isHttp) {
        throw new HttpError(409, "Reminder is already being sent by another concurrent request.", {
          code: "ALREADY_SENDING",
          reminderId,
          status: "SENDING",
        });
      }
      return { reminderId, status: "SENDING", skipped: true, reason: "ALREADY_SENDING" };
    }
    if (status === "CANCELLED") {
      if (isHttp) {
        throw new HttpError(409, "Reminder has been CANCELLED and cannot be sent.", {
          code: "CANCELLED",
        });
      }
      return { reminderId, status: "CANCELLED", skipped: true, reason: "CANCELLED" };
    }
    throw new HttpError(409, "Reminder is not eligible for publishing (status=" + status + ")");
  }

  const subject = item.subject?.S ?? ("Task Reminder - " + reminderId);
  const message = item.message?.S ?? [
    "Task Reminder: EventBridge Scheduler -> Lambda -> SNS -> Email",
    "Reminder ID: " + reminderId,
    "Scheduled (UTC): " + item.scheduledAtUtc.S,
    "Lambda execution (UTC): " + new Date().toISOString(),
    "Lambda request ID: " + lockOwner,
  ].join("\n");

  let published;
  try {
    published = await sns.send(new PublishCommand({
      TopicArn: process.env.SNS_TOPIC_ARN,
      Subject: subject,
      Message: message,
      MessageAttributes: { recipientKey: { DataType: "String", StringValue: item.recipientKey.S } },
    }));
  } catch (error) {
    console.error({
      operation: "PublishReminder",
      status: "PUBLISH_FAILED",
      reminderId,
      error: error.name,
      attempts: error.$metadata?.attempts,
    });
    try {
      await db.send(new UpdateItemCommand({
        TableName: tableName,
        Key: { reminderId: { S: reminderId } },
        UpdateExpression: "SET #status = :failed, lastError = :error REMOVE lockOwner, lockExpiresAt",
        ConditionExpression: "attribute_exists(reminderId) AND #status = :sending AND lockOwner = :reqId",
        ExpressionAttributeNames: { "#status": "status" },
        ExpressionAttributeValues: {
          ":failed": { S: "PUBLISH_FAILED" },
          ":sending": { S: "SENDING" },
          ":reqId": { S: lockOwner },
          ":error": { S: String(error.message).slice(0, 1000) },
        },
      }));
    } catch (statusError) {
      console.error({ operation: "ReleaseLockOnFailure", reminderId, error: statusError.name });
    }
    throw new HttpError(502, "SNS publish failed: " + error.message);
  }

  await db.send(new UpdateItemCommand({
    TableName: tableName,
    Key: { reminderId: { S: reminderId } },
    UpdateExpression: "SET #status = :published, publishedAt = :at, snsMessageId = :id REMOVE lastError, lockOwner, lockExpiresAt",
    ConditionExpression: "attribute_exists(reminderId) AND #status = :sending AND lockOwner = :reqId",
    ExpressionAttributeNames: { "#status": "status" },
    ExpressionAttributeValues: {
      ":published": { S: "PUBLISHED" },
      ":sending": { S: "SENDING" },
      ":reqId": { S: lockOwner },
      ":at": { S: new Date().toISOString() },
      ":id": { S: published.MessageId },
    },
  }));

  const record = {
    reminderId,
    status: "PUBLISHED",
    snsMessageId: published.MessageId,
    attemptCount: Number(item.attemptCount?.N || 1),
    requestId: lockOwner,
  };
  console.info({ operation: "PublishReminder", ...record });
  return record;
}

export async function handler(event, context) {
  const isHttp = Boolean(event && event.requestContext && event.requestContext.http);
  try {
    const reminderId = extractReminderId(event, isHttp);
    const user = isHttp ? await identity(event) : null;
    const record = await sendReminder(reminderId, context, isHttp, user);
    return isHttp ? jsonResponse(200, record) : record;
  } catch (error) {
    if (!isHttp) throw error;
    const statusCode = error.statusCode || 500;
    const body = { error: error.message, ...(error instanceof HttpError ? error.extra : {}) };
    const log = statusCode >= 500 ? console.error : console.warn;
    log({ operation: "SendReminderHttp", statusCode, error: error.name });
    return jsonResponse(statusCode, body);
  }
}
