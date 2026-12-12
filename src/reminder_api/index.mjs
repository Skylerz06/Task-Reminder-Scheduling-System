import { randomUUID, createHash } from "node:crypto";
import {
  DynamoDBClient,
  PutItemCommand,
  UpdateItemCommand,
  GetItemCommand,
  ScanCommand,
} from "@aws-sdk/client-dynamodb";
import {
  SchedulerClient,
  CreateScheduleCommand,
  UpdateScheduleCommand,
  DeleteScheduleCommand,
  GetScheduleCommand,
} from "@aws-sdk/client-scheduler";

const db = new DynamoDBClient({});
const scheduler = new SchedulerClient({});
const tableName = process.env.TABLE_NAME;
const groupName = process.env.SCHEDULE_GROUP;
const senderArn = process.env.SENDER_FUNCTION_ARN;
const roleArn = process.env.SCHEDULER_ROLE_ARN;
const prefix = process.env.RESOURCE_PREFIX;

const AWS_REGION = process.env.AWS_REGION || "us-east-1";
const REGION_DST_TIMEZONE = {
  "us-east-1": "America/New_York",
  "us-west-2": "America/Los_Angeles",
};
const REGIONAL_DST_TZ = REGION_DST_TIMEZONE[AWS_REGION] || "America/New_York";
const ALLOWED_TIMEZONES = new Set(["UTC", REGIONAL_DST_TZ]);

const UUID_V4 = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const IDEMP_KEY_RE = /^[A-Za-z0-9_.:-]{8,128}$/;
const WALL_CLOCK_RE = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2}))?$/;
const MIN_LEAD_MS = 30 * 1000;
const MAX_FUTURE_MS = 365 * 24 * 60 * 60 * 1000;
const IDEMP_LOCK_LEASE_MS = 60 * 1000;

class HttpError extends Error {
  constructor(statusCode, message, extra = {}) {
    super(message);
    this.statusCode = statusCode;
    this.extra = extra;
  }
}

function jsonResponse(statusCode, payload, extraHeaders = {}) {
  return {
    statusCode,
    headers: {
      "content-type": "application/json; charset=utf-8",
      ...extraHeaders,
    },
    body: JSON.stringify(payload),
  };
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function parseHttpBody(event) {
  if (event.body === undefined || event.body === null || event.body === "") {
    return {};
  }
  const raw = event.isBase64Encoded
    ? Buffer.from(event.body, "base64").toString("utf8")
    : event.body;
  try {
    return JSON.parse(raw);
  } catch {
    throw new HttpError(400, "Request body must be valid JSON.");
  }
}

function getHeaderCaseInsensitive(headers, name) {
  if (!headers || typeof headers !== "object") return undefined;
  const target = name.toLowerCase();
  for (const [k, v] of Object.entries(headers)) {
    if (k.toLowerCase() === target) return v;
  }
  return undefined;
}

function validateUuid(id) {
  if (typeof id !== "string" || !UUID_V4.test(id)) {
    throw new HttpError(400, "Invalid reminderId UUID.");
  }
}

function validateIdempotencyKey(key) {
  if (key === undefined || key === null || key === "") return undefined;
  if (typeof key !== "string" || !IDEMP_KEY_RE.test(key.trim())) {
    throw new HttpError(400, "Idempotency-Key must be 8-128 characters using letters, digits, _, ., :, or -.");
  }
  return key.trim();
}

function validateTimeZone(tz) {
  if (typeof tz !== "string" || !tz.trim()) {
    throw new HttpError(400, "timezone must be a non-empty string.");
  }
  const normalized = tz.trim();
  if (!ALLOWED_TIMEZONES.has(normalized)) {
    throw new HttpError(
      400,
      `Unsupported timezone "${normalized}" for region ${AWS_REGION}. Only UTC and ${REGIONAL_DST_TZ} (DST) are allowed.`,
      { code: "UNSUPPORTED_TIMEZONE", allowedTimezones: [...ALLOWED_TIMEZONES] }
    );
  }
  return normalized;
}

function computeRequestHash(payload) {
  const canonical = {
    subject: payload.subject === undefined ? null : payload.subject.trim(),
    message: payload.message === undefined ? null : payload.message.trim(),
    delayMinutes: payload.delayMinutes === undefined ? null : payload.delayMinutes,
    scheduledAt: payload.scheduledAt === undefined ? null : payload.scheduledAt.trim(),
    timezone: payload.timezone === undefined ? "UTC" : payload.timezone.trim(),
  };
  return createHash("sha256").update(JSON.stringify(canonical)).digest("hex");
}

function getTimeZoneOffsetMs(utcDate, timeZone) {
  const parts = new Intl.DateTimeFormat("en-US", {
    timeZone,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    hourCycle: "h23",
  }).formatToParts(utcDate);
  const map = Object.fromEntries(parts.map((p) => [p.type, Number(p.value)]));
  const asUtc = Date.UTC(map.year, map.month - 1, map.day, map.hour, map.minute, map.second);
  return asUtc - utcDate.getTime();
}

function formatInTimeZone(utcDate, timeZone) {
  const parts = new Intl.DateTimeFormat("en-US", {
    timeZone,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    hourCycle: "h23",
  }).formatToParts(utcDate);
  const map = Object.fromEntries(parts.map((p) => [p.type, p.value]));
  return `${map.year}-${map.month}-${map.day}T${map.hour}:${map.minute}:${map.second}`;
}

function zonedWallClockToUtc(wallClockStr, timeZone) {
  const m = WALL_CLOCK_RE.exec(wallClockStr);
  if (!m) {
    throw new HttpError(400, "scheduledAt must be YYYY-MM-DDTHH:mm[:ss] or an ISO 8601 datetime.");
  }
  const Y = Number(m[1]);
  const M = Number(m[2]);
  const D = Number(m[3]);
  const h = Number(m[4]);
  const min = Number(m[5]);
  const s = Number(m[6] ?? "0");
  const check = new Date(Date.UTC(Y, M - 1, D, h, min, s));
  if (
    check.getUTCFullYear() !== Y ||
    check.getUTCMonth() !== M - 1 ||
    check.getUTCDate() !== D ||
    check.getUTCHours() !== h ||
    check.getUTCMinutes() !== min ||
    check.getUTCSeconds() !== s
  ) {
    throw new HttpError(400, "scheduledAt is not a valid calendar date/time.");
  }

  const pad = (n) => String(n).padStart(2, "0");
  const localExpression = `${Y}-${pad(M)}-${pad(D)}T${pad(h)}:${pad(min)}:${pad(s)}`;
  const wallMs = check.getTime();

  // Probe +/- 24h to capture both offsets across any DST transition
  const offBefore = getTimeZoneOffsetMs(new Date(wallMs - 24 * 3600_000), timeZone);
  const offAfter = getTimeZoneOffsetMs(new Date(wallMs + 24 * 3600_000), timeZone);
  const candidates = [];
  for (const off of new Set([offBefore, offAfter])) {
    const cand = new Date(wallMs - off);
    if (formatInTimeZone(cand, timeZone) === localExpression) {
      candidates.push(cand);
    }
  }

  if (candidates.length === 0) {
    throw new HttpError(
      400,
      `scheduledAt (${localExpression}) does not exist in ${timeZone} due to DST spring-forward gap.`,
      { code: "DST_NONEXISTENT_TIME", timezone: timeZone }
    );
  }

  candidates.sort((a, b) => a.getTime() - b.getTime());
  return {
    utcDate: candidates[0], // First occurrence (matches AWS EventBridge Scheduler behavior on Fall Back)
    localExpression,
    dstAmbiguous: candidates.length > 1,
  };
}

function resolveScheduleTime(payload) {
  const hasScheduledAt = payload.scheduledAt !== undefined;
  const hasDelay = payload.delayMinutes !== undefined;
  if (hasScheduledAt && hasDelay) {
    throw new HttpError(400, "Provide either scheduledAt or delayMinutes, not both.");
  }

  const timezone = payload.timezone === undefined ? "UTC" : validateTimeZone(payload.timezone);

  if (hasScheduledAt) {
    if (typeof payload.scheduledAt !== "string" || !payload.scheduledAt.trim()) {
      throw new HttpError(400, "scheduledAt must be a non-empty datetime string.");
    }
    const raw = payload.scheduledAt.trim();
    let utcDate;
    let localExpression;
    let dstAmbiguous = false;

    if (WALL_CLOCK_RE.test(raw)) {
      const resolved = zonedWallClockToUtc(raw, timezone);
      utcDate = resolved.utcDate;
      localExpression = resolved.localExpression;
      dstAmbiguous = resolved.dstAmbiguous;
    } else {
      utcDate = new Date(raw);
      if (Number.isNaN(utcDate.getTime())) {
        throw new HttpError(400, "scheduledAt is not a valid ISO 8601 datetime.");
      }
      localExpression = formatInTimeZone(utcDate, timezone);
    }

    const delta = utcDate.getTime() - Date.now();
    if (delta < MIN_LEAD_MS) {
      throw new HttpError(400, "scheduledAt must be at least 30 seconds in the future.");
    }
    if (delta > MAX_FUTURE_MS) {
      throw new HttpError(400, "scheduledAt must be within 1 year from now.");
    }

    return {
      scheduledAtUtc: utcDate.toISOString(),
      scheduledAtLocal: localExpression,
      timezone,
      dstAmbiguous,
      expression: "at(" + localExpression + ")",
    };
  }

  const delay = hasDelay ? payload.delayMinutes : 1;
  if (!Number.isInteger(delay) || delay < 1 || delay > 60) {
    throw new HttpError(400, "delayMinutes must be an integer from 1 to 60.");
  }
  const due = new Date((Math.floor((Date.now() + delay * 60000) / 60000) + 1) * 60000);
  const scheduledAtUtc = due.toISOString();
  const localExpression = formatInTimeZone(due, timezone);
  return {
    scheduledAtUtc,
    scheduledAtLocal: localExpression,
    timezone,
    dstAmbiguous: false,
    expression: "at(" + localExpression + ")",
  };
}

function validateSubjectAndMessage(payload) {
  const { subject, message } = payload;
  if (subject !== undefined && (typeof subject !== "string" ||
      !subject.trim() || [...subject].length >= 100 || /[\u0000-\u001f\u007f]/u.test(subject))) {
    throw new HttpError(400, "subject must be non-empty, fewer than 100 characters and contain no control characters.");
  }
  if (message !== undefined && (typeof message !== "string" ||
      !message.trim() || Buffer.byteLength(message, "utf8") > 240 * 1024)) {
    throw new HttpError(400, "message must be non-empty and at most 240 KiB in UTF-8.");
  }
}

function serializeItem(item) {
  return {
    reminderId: item.reminderId?.S,
    subject: item.subject?.S ?? null,
    message: item.message?.S ?? null,
    scheduledAtUtc: item.scheduledAtUtc?.S ?? null,
    scheduledAtLocal: item.scheduledAtLocal?.S ?? null,
    timezone: item.timezone?.S ?? "UTC",
    dstAmbiguous: item.dstAmbiguous?.BOOL ?? false,
    scheduleName: item.scheduleName?.S ?? null,
    status: item.status?.S ?? "UNKNOWN",
    version: item.version?.N ? Number(item.version.N) : 1,
    attemptCount: item.attemptCount?.N ? Number(item.attemptCount.N) : 0,
    createdAt: item.createdAt?.S ?? null,
    updatedAt: item.updatedAt?.S ?? null,
    publishedAt: item.publishedAt?.S ?? null,
    cancelledAt: item.cancelledAt?.S ?? null,
    snsMessageId: item.snsMessageId?.S ?? null,
    lastError: item.lastError?.S ?? null,
  };
}

async function setStatus(reminderId, status, error) {
  const names = { "#status": "status" };
  const values = { ":creating": { S: "CREATING" }, ":next": { S: status } };
  let expression = "SET #status = :next";
  if (error) {
    expression += ", lastError = :error";
    values[":error"] = { S: String(error.message || error).slice(0, 1000) };
  }
  try {
    await db.send(new UpdateItemCommand({
      TableName: tableName,
      Key: { reminderId: { S: reminderId } },
      UpdateExpression: expression,
      ConditionExpression: "#status = :creating",
      ExpressionAttributeNames: names,
      ExpressionAttributeValues: values,
    }));
    return status;
  } catch (err) {
    if (err.name !== "ConditionalCheckFailedException") throw err;
    const current = await db.send(new GetItemCommand({
      TableName: tableName,
      Key: { reminderId: { S: reminderId } },
      ConsistentRead: true,
    }));
    if (!current.Item) throw new Error("Reminder disappeared during creation: " + reminderId);
    return current.Item.status.S;
  }
}

async function resolveExistingIdempotency(idempRecordKey, requestHash) {
  for (let attempt = 0; attempt < 4; attempt++) {
    const res = await db.send(new GetItemCommand({
      TableName: tableName,
      Key: { reminderId: { S: idempRecordKey } },
      ConsistentRead: true,
    }));
    const rec = res.Item;
    if (!rec) {
      throw new HttpError(409, "Idempotency record disappeared; retry with a new Idempotency-Key.");
    }
    if (rec.requestHash?.S !== requestHash) {
      throw new HttpError(409, "Idempotency-Key was already used with a different request payload.", {
        code: "IDEMPOTENCY_PAYLOAD_MISMATCH",
      });
    }
    const state = rec.state?.S;
    if (state === "COMPLETED") {
      const targetId = rec.targetReminderId?.S;
      const reminder = await getReminder(targetId);
      return { replay: true, data: { ...reminder, idempotentReplay: true } };
    }
    if (state === "FAILED") {
      throw new HttpError(409, "Previous request with this Idempotency-Key failed: " + (rec.lastError?.S || "unknown error") + ". Use a new Idempotency-Key to retry.", {
        code: "IDEMPOTENCY_PREVIOUS_FAILED",
      });
    }
    if (attempt < 3) {
      await sleep(250);
    }
  }
  throw new HttpError(409, "A request with this Idempotency-Key is currently in progress. Retry shortly.", {
    code: "IDEMPOTENCY_IN_PROGRESS",
  });
}

async function createReminder(payload, headerIdempKey) {
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    throw new HttpError(400, "Request payload must be a JSON object.");
  }
  const allowedKeys = ["subject", "message", "delayMinutes", "scheduledAt", "timezone", "idempotencyKey"];
  if (Object.keys(payload).some((key) => !allowedKeys.includes(key))) {
    throw new HttpError(400, "Accepted fields: " + allowedKeys.join(", ") + ".");
  }
  validateSubjectAndMessage(payload);
  const { scheduledAtUtc, scheduledAtLocal, timezone, dstAmbiguous, expression } = resolveScheduleTime(payload);

  const idempotencyKey = validateIdempotencyKey(headerIdempKey ?? payload.idempotencyKey);
  const reminderId = randomUUID();
  const idempRecordKey = idempotencyKey ? "IDEMP#" + idempotencyKey : null;
  const now = new Date().toISOString();

  if (idempRecordKey) {
    const requestHash = computeRequestHash(payload);
    try {
      await db.send(new PutItemCommand({
        TableName: tableName,
        Item: {
          reminderId: { S: idempRecordKey },
          recordType: { S: "IDEMPOTENCY" },
          idempotencyKey: { S: idempotencyKey },
          requestHash: { S: requestHash },
          targetReminderId: { S: reminderId },
          state: { S: "IN_PROGRESS" },
          createdAt: { S: now },
          lockExpiresAt: { N: String(Date.now() + IDEMP_LOCK_LEASE_MS) },
        },
        ConditionExpression: "attribute_not_exists(reminderId)",
      }));
    } catch (err) {
      if (err.name === "ConditionalCheckFailedException") {
        return await resolveExistingIdempotency(idempRecordKey, requestHash);
      }
      throw err;
    }
  }

  try {
    const scheduleName = prefix + "-job-" + reminderId;
    const item = {
      reminderId: { S: reminderId },
      scheduledAtUtc: { S: scheduledAtUtc },
      scheduledAtLocal: { S: scheduledAtLocal },
      timezone: { S: timezone },
      dstAmbiguous: { BOOL: dstAmbiguous },
      scheduleName: { S: scheduleName },
      status: { S: "CREATING" },
      version: { N: "1" },
      attemptCount: { N: "0" },
      createdAt: { S: now },
    };
    if (payload.subject !== undefined) item.subject = { S: payload.subject.trim() };
    if (payload.message !== undefined) item.message = { S: payload.message.trim() };
    if (idempotencyKey) item.idempotencyKey = { S: idempotencyKey };

    await db.send(new PutItemCommand({
      TableName: tableName,
      Item: item,
      ConditionExpression: "attribute_not_exists(reminderId)",
    }));

    const target = {
      Arn: senderArn,
      RoleArn: roleArn,
      Input: JSON.stringify({ reminderId }),
      RetryPolicy: { MaximumEventAgeInSeconds: 300, MaximumRetryAttempts: 0 },
    };
    try {
      await scheduler.send(new CreateScheduleCommand({
        Name: scheduleName,
        GroupName: groupName,
        ClientToken: reminderId,
        Description: "Task Reminder " + reminderId,
        ScheduleExpression: expression,
        ScheduleExpressionTimezone: timezone,
        FlexibleTimeWindow: { Mode: "OFF" },
        State: "ENABLED",
        ActionAfterCompletion: "DELETE",
        Target: target,
      }));
    } catch (error) {
      let found = false;
      let absent = false;
      try {
        const existing = await scheduler.send(new GetScheduleCommand({
          Name: scheduleName,
          GroupName: groupName,
        }));
        found = existing.ScheduleExpression === expression &&
          existing.Target.Arn === senderArn &&
          existing.Target.RoleArn === roleArn &&
          JSON.parse(existing.Target.Input).reminderId === reminderId;
      } catch (lookupError) {
        absent = lookupError.name === "ResourceNotFoundException";
      }
      if (!found) {
        const definite = absent && ["ValidationException", "AccessDeniedException",
          "ResourceNotFoundException", "ServiceQuotaExceededException"].includes(error.name);
        const status = definite ? "SCHEDULE_FAILED" : "SCHEDULE_UNKNOWN";
        try { await setStatus(reminderId, status, error); } catch {}
        throw new HttpError(500, "Reminder " + reminderId + ": " + status + "; " + error.message);
      }
    }

    const status = await setStatus(reminderId, "SCHEDULED");
    if (idempRecordKey) {
      await db.send(new UpdateItemCommand({
        TableName: tableName,
        Key: { reminderId: { S: idempRecordKey } },
        UpdateExpression: "SET #state = :completed, completedAt = :at",
        ExpressionAttributeNames: { "#state": "state" },
        ExpressionAttributeValues: {
          ":completed": { S: "COMPLETED" },
          ":at": { S: new Date().toISOString() },
        },
      }));
    }

    const data = {
      reminderId,
      subject: payload.subject?.trim() ?? null,
      message: payload.message?.trim() ?? null,
      scheduleName,
      scheduledAtUtc,
      scheduledAtLocal,
      timezone,
      dstAmbiguous,
      status,
      version: 1,
      attemptCount: 0,
      createdAt: now,
    };
    console.log(JSON.stringify({ action: "CREATE", reminderId, status, scheduledAtUtc, timezone, dstAmbiguous }));
    return { replay: false, data };
  } catch (error) {
    if (idempRecordKey) {
      try {
        await db.send(new UpdateItemCommand({
          TableName: tableName,
          Key: { reminderId: { S: idempRecordKey } },
          UpdateExpression: "SET #state = :failed, lastError = :err",
          ExpressionAttributeNames: { "#state": "state" },
          ExpressionAttributeValues: {
            ":failed": { S: "FAILED" },
            ":err": { S: String(error.message || error).slice(0, 500) },
          },
        }));
      } catch {}
    }
    throw error;
  }
}

async function listReminders(statusFilter) {
  const items = [];
  let exclusiveStartKey;
  do {
    const res = await db.send(new ScanCommand({
      TableName: tableName,
      ExclusiveStartKey: exclusiveStartKey,
    }));
    for (const raw of res.Items ?? []) {
      if (raw.recordType?.S === "IDEMPOTENCY") continue;
      const item = serializeItem(raw);
      if (!statusFilter || item.status === statusFilter) {
        items.push(item);
      }
    }
    exclusiveStartKey = res.LastEvaluatedKey;
  } while (exclusiveStartKey && items.length < 500);

  items.sort((a, b) => (b.createdAt || "").localeCompare(a.createdAt || ""));
  return { count: items.length, allowedTimezones: [...ALLOWED_TIMEZONES], items };
}

async function getReminder(reminderId) {
  validateUuid(reminderId);
  const res = await db.send(new GetItemCommand({
    TableName: tableName,
    Key: { reminderId: { S: reminderId } },
    ConsistentRead: true,
  }));
  if (!res.Item || res.Item.recordType?.S === "IDEMPOTENCY") {
    throw new HttpError(404, "Reminder not found: " + reminderId);
  }
  return serializeItem(res.Item);
}

async function updateReminder(reminderId, payload, ifMatchHeader) {
  validateUuid(reminderId);
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
    throw new HttpError(400, "Request payload must be a JSON object.");
  }
  const allowedKeys = ["subject", "message", "delayMinutes", "scheduledAt", "timezone", "expectedVersion"];
  const keys = Object.keys(payload);
  if (!keys.filter((k) => k !== "expectedVersion").length) {
    throw new HttpError(400, "Provide at least one field to update.");
  }
  if (keys.some((key) => !allowedKeys.includes(key))) {
    throw new HttpError(400, "Accepted fields: " + allowedKeys.join(", ") + ".");
  }
  validateSubjectAndMessage(payload);

  let expectedVersion = payload.expectedVersion;
  if (expectedVersion === undefined && ifMatchHeader !== undefined) {
    const parsed = Number(String(ifMatchHeader).replace(/"/g, "").trim());
    if (!Number.isInteger(parsed) || parsed < 1) {
      throw new HttpError(400, "If-Match header must be a positive integer version.");
    }
    expectedVersion = parsed;
  }
  if (expectedVersion !== undefined && (!Number.isInteger(expectedVersion) || expectedVersion < 1)) {
    throw new HttpError(400, "expectedVersion must be a positive integer.");
  }

  const currentRes = await db.send(new GetItemCommand({
    TableName: tableName,
    Key: { reminderId: { S: reminderId } },
    ConsistentRead: true,
  }));
  const current = currentRes.Item;
  if (!current || current.recordType?.S === "IDEMPOTENCY") {
    throw new HttpError(404, "Reminder not found: " + reminderId);
  }
  if (current.status?.S !== "SCHEDULED") {
    throw new HttpError(409, "Only SCHEDULED reminders can be edited (current status=" + current.status?.S + ").", {
      code: "INVALID_STATE",
      currentStatus: current.status?.S,
    });
  }

  const timeChanged =
    payload.scheduledAt !== undefined ||
    payload.delayMinutes !== undefined ||
    payload.timezone !== undefined;

  let scheduledAtUtc = current.scheduledAtUtc.S;
  let scheduledAtLocal = current.scheduledAtLocal?.S ?? current.scheduledAtUtc.S.slice(0, 19);
  let timezone = ALLOWED_TIMEZONES.has(current.timezone?.S) ? current.timezone.S : "UTC";
  let dstAmbiguous = current.dstAmbiguous?.BOOL ?? false;
  let expression = "at(" + scheduledAtLocal + ")";

  if (timeChanged) {
    const timePayload = {
      scheduledAt: payload.scheduledAt,
      delayMinutes: payload.delayMinutes,
      timezone: payload.timezone ?? timezone,
    };
    if (timePayload.scheduledAt === undefined && timePayload.delayMinutes === undefined) {
      timePayload.scheduledAt = scheduledAtUtc;
    }
    const resolved = resolveScheduleTime(timePayload);
    scheduledAtUtc = resolved.scheduledAtUtc;
    scheduledAtLocal = resolved.scheduledAtLocal;
    timezone = resolved.timezone;
    dstAmbiguous = resolved.dstAmbiguous;
    expression = resolved.expression;
  }

  const now = new Date().toISOString();
  const sets = [
    "scheduledAtUtc = :utc",
    "scheduledAtLocal = :local",
    "#tz = :tz",
    "dstAmbiguous = :dstAmb",
    "updatedAt = :updatedAt",
    "#ver = if_not_exists(#ver, :one) + :one",
  ];
  const names = { "#status": "status", "#tz": "timezone", "#ver": "version" };
  const values = {
    ":scheduled": { S: "SCHEDULED" },
    ":utc": { S: scheduledAtUtc },
    ":local": { S: scheduledAtLocal },
    ":tz": { S: timezone },
    ":dstAmb": { BOOL: dstAmbiguous },
    ":updatedAt": { S: now },
    ":one": { N: "1" },
  };
  if (payload.subject !== undefined) {
    sets.push("subject = :subject");
    values[":subject"] = { S: payload.subject.trim() };
  }
  if (payload.message !== undefined) {
    sets.push("message = :message");
    values[":message"] = { S: payload.message.trim() };
  }

  let condition = "attribute_exists(reminderId) AND #status = :scheduled";
  if (expectedVersion !== undefined) {
    values[":expected"] = { N: String(expectedVersion) };
    if (expectedVersion === 1) {
      condition += " AND (#ver = :expected OR attribute_not_exists(#ver))";
    } else {
      condition += " AND #ver = :expected";
    }
  }

  let updated;
  try {
    updated = await db.send(new UpdateItemCommand({
      TableName: tableName,
      Key: { reminderId: { S: reminderId } },
      UpdateExpression: "SET " + sets.join(", "),
      ConditionExpression: condition,
      ExpressionAttributeNames: names,
      ExpressionAttributeValues: values,
      ReturnValues: "ALL_NEW",
    }));
  } catch (err) {
    if (err.name === "ConditionalCheckFailedException") {
      throw new HttpError(409, "Version or status conflict: reminder was modified or sent concurrently. Reload and retry.", {
        code: "VERSION_CONFLICT",
      });
    }
    throw err;
  }

  if (timeChanged) {
    const scheduleName = current.scheduleName?.S ?? (prefix + "-job-" + reminderId);
    const scheduleInput = {
      Name: scheduleName,
      GroupName: groupName,
      Description: "Task Reminder " + reminderId,
      ScheduleExpression: expression,
      ScheduleExpressionTimezone: timezone,
      FlexibleTimeWindow: { Mode: "OFF" },
      State: "ENABLED",
      ActionAfterCompletion: "DELETE",
      Target: {
        Arn: senderArn,
        RoleArn: roleArn,
        Input: JSON.stringify({ reminderId }),
        RetryPolicy: { MaximumEventAgeInSeconds: 300, MaximumRetryAttempts: 0 },
      },
    };
    try {
      await scheduler.send(new UpdateScheduleCommand(scheduleInput));
    } catch (err) {
      if (err.name === "ResourceNotFoundException") {
        await scheduler.send(new CreateScheduleCommand(scheduleInput));
      } else {
        throw new HttpError(500, "DynamoDB updated but EventBridge schedule update failed: " + err.message);
      }
    }
  }

  const result = serializeItem(updated.Attributes);
  console.log(JSON.stringify({ action: "UPDATE", reminderId, version: result.version, scheduledAtUtc, timezone, dstAmbiguous }));
  return result;
}

async function cancelReminder(reminderId) {
  validateUuid(reminderId);
  const now = new Date().toISOString();

  let updated;
  try {
    updated = await db.send(new UpdateItemCommand({
      TableName: tableName,
      Key: { reminderId: { S: reminderId } },
      UpdateExpression: "SET #status = :cancelled, cancelledAt = :now, updatedAt = :now, #ver = if_not_exists(#ver, :one) + :one",
      ConditionExpression: "attribute_exists(reminderId) AND #status IN (:creating, :scheduled, :unknown, :failed)",
      ExpressionAttributeNames: { "#status": "status", "#ver": "version" },
      ExpressionAttributeValues: {
        ":cancelled": { S: "CANCELLED" },
        ":creating": { S: "CREATING" },
        ":scheduled": { S: "SCHEDULED" },
        ":unknown": { S: "SCHEDULE_UNKNOWN" },
        ":failed": { S: "PUBLISH_FAILED" },
        ":now": { S: now },
        ":one": { N: "1" },
      },
      ReturnValues: "ALL_NEW",
    }));
  } catch (err) {
    if (err.name !== "ConditionalCheckFailedException") throw err;
    const currentRes = await db.send(new GetItemCommand({
      TableName: tableName,
      Key: { reminderId: { S: reminderId } },
      ConsistentRead: true,
    }));
    const current = currentRes.Item;
    if (!current || current.recordType?.S === "IDEMPOTENCY") {
      throw new HttpError(404, "Reminder not found: " + reminderId);
    }
    const st = current.status?.S;
    if (st === "CANCELLED") {
      return { ...serializeItem(current), alreadyCancelled: true };
    }
    if (st === "PUBLISHED") {
      throw new HttpError(409, "Cannot cancel a reminder that is already PUBLISHED.", { code: "ALREADY_PUBLISHED" });
    }
    if (st === "SENDING") {
      throw new HttpError(409, "Reminder is currently being sent and cannot be cancelled.", { code: "CURRENTLY_SENDING" });
    }
    throw new HttpError(409, "Cannot cancel reminder in status: " + st);
  }

  const scheduleName = updated.Attributes.scheduleName?.S ?? (prefix + "-job-" + reminderId);
  try {
    await scheduler.send(new DeleteScheduleCommand({
      Name: scheduleName,
      GroupName: groupName,
    }));
  } catch (err) {
    if (err.name !== "ResourceNotFoundException") {
      console.error(JSON.stringify({ action: "DELETE_SCHEDULE_WARN", reminderId, error: err.message }));
    }
  }

  const result = serializeItem(updated.Attributes);
  console.log(JSON.stringify({ action: "CANCEL", reminderId, version: result.version }));
  return result;
}

export async function handler(event) {
  const isHttp = Boolean(event && event.requestContext && event.requestContext.http);
  try {
    if (!isHttp) {
      const { data } = await createReminder(event, undefined);
      return data;
    }

    const method = event.requestContext.http.method;
    const reminderId = event.pathParameters?.reminderId;

    if (method === "GET" && !reminderId) {
      const statusFilter = event.queryStringParameters?.status || undefined;
      return jsonResponse(200, await listReminders(statusFilter));
    }
    if (method === "GET" && reminderId) {
      return jsonResponse(200, await getReminder(reminderId));
    }
    if (method === "POST" && !reminderId) {
      const payload = parseHttpBody(event);
      const headerKey = getHeaderCaseInsensitive(event.headers, "idempotency-key");
      const { replay, data } = await createReminder(payload, headerKey);
      return jsonResponse(replay ? 200 : 201, data, replay ? { "x-idempotent-replay": "true" } : {});
    }
    if (method === "PUT" && reminderId) {
      const payload = parseHttpBody(event);
      const ifMatch = getHeaderCaseInsensitive(event.headers, "if-match");
      return jsonResponse(200, await updateReminder(reminderId, payload, ifMatch));
    }
    if (method === "DELETE" && reminderId) {
      return jsonResponse(200, await cancelReminder(reminderId));
    }

    return jsonResponse(404, { error: "Route not found." });
  } catch (error) {
    if (!isHttp) throw error;
    const statusCode = error instanceof HttpError ? error.statusCode : 500;
    const body = { error: error.message, ...(error instanceof HttpError ? error.extra : {}) };
    console.error(JSON.stringify({ operation: "ReminderApiHttp", statusCode, ...body }));
    return jsonResponse(statusCode, body);
  }
}
