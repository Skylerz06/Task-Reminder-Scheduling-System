#!/usr/bin/env bash
# Deploy reminder creation and delivery Lambdas.
set -euo pipefail

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<HELP
Usage: bash scripts/$(basename -- "$0") --email GROUP_EMAIL [options]
  --region REGION   us-east-1 or us-west-2 (default: us-east-1)
  --prefix NAME     Resource prefix (default: task-reminder)
  --help            Show help
HELP
}

init_setup() {
  export AWS_PAGER=""
  EMAIL="" REGION="us-east-1" PREFIX="task-reminder"
  while (($#)); do
    case "$1" in
      --help|-h) usage; exit 0 ;;
      --email|--region|--prefix)
        (($# >= 2)) || die "Missing value for $1"
        case "$1" in
          --email) EMAIL=$2 ;; --region) REGION=$2 ;; --prefix) PREFIX=$2 ;;
        esac
        shift 2 ;;
      *) die "Unknown argument: $1 (see --help)" ;;
    esac
  done
  [[ "$REGION" == us-east-1 || "$REGION" == us-west-2 ]] || die "Use us-east-1 or us-west-2."
  [[ "$EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die "Provide --email with the group's address."
  [[ "$PREFIX" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,22}$ ]] || die "Prefix must be 1-23 characters, start with a letter or digit, and contain only letters, digits, _ or -."
  local tool
  for tool in aws jq mktemp; do
    command -v "$tool" >/dev/null || die "Missing CloudShell tool: $tool"
  done
  TMP_BASE=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
  WORK_DIR=$(mktemp -d "${TMP_BASE}/task-reminder.XXXXXXXX")
  trap cleanup_local EXIT
  trap 'printf "Setup stopped at line %s. Already-created AWS resources may remain; no rollback or IAM changes.\n" "$LINENO" >&2' ERR
  IDENTITY=$(aws_cmd sts get-caller-identity)
  ACCOUNT=$(jq -r '.Account' <<<"$IDENTITY")
  PARTITION=$(jq -r '.Arn | split(":")[1]' <<<"$IDENTITY")
  TOPIC_NAME="${PREFIX}-email"
  TOPIC_ARN="arn:${PARTITION}:sns:${REGION}:${ACCOUNT}:${TOPIC_NAME}"
  TABLE_NAME="${PREFIX}-db"
  CREATE_FUNCTION_NAME="${PREFIX}-create"
  SENDER_FUNCTION_NAME="${PREFIX}-sender"
  SENDER_FUNCTION_ARN="arn:${PARTITION}:lambda:${REGION}:${ACCOUNT}:function:${SENDER_FUNCTION_NAME}"
  GROUP_NAME="${PREFIX}-sg"
  TAGS_MAP=$(jq -cn --arg deployment "$PREFIX" '{Project:"TaskReminder",Deployment:$deployment}')
  printf 'Account: %s | Region: %s | Prefix: %s\n' "$ACCOUNT" "$REGION" "$PREFIX"
}

cleanup_local() {
  if [[ -d "$WORK_DIR" && "$WORK_DIR" == "$TMP_BASE"/task-reminder.* ]]; then
    rm -rf -- "$WORK_DIR"
  fi
}

aws_cmd() { aws --region "$REGION" --no-cli-pager "$@" --output json; }

# Explicit not-found only; denied/throttled/network requests stop setup.

lookup() {
  local output_name=$1 missing_code=$2 response error_text
  shift 2
  if response=$(aws_cmd "$@" 2>"$WORK_DIR/aws-error"); then
    printf -v "$output_name" '%s' "$response"
    return 0
  fi
  error_text=$(<"$WORK_DIR/aws-error")
  if [[ "$error_text" == *"($missing_code)"* ]]; then
    printf -v "$output_name" ''
    return 1
  fi
  printf '%s\n' "$error_text" >&2
  die "AWS operation failed; not treated as a missing resource."
}

require_owned() {
  local actual=$1 resource=$2
  jq -e --arg prefix "$PREFIX" '
    .Project == "TaskReminder" and .Deployment == $prefix
  ' <<<"$actual" >/dev/null || die "Refusing to modify $resource: Project/Deployment tags do not match."
}

verify_role() {
  local role principal
  role=$(aws_cmd iam get-role --role-name LabRole)
  ROLE_ARN=$(jq -r '.Role.Arn' <<<"$role")
  for principal in "$@"; do
    jq -e --arg principal "$principal" '
      [.Role.AssumeRolePolicyDocument.Statement[] |
        select(.Effect == "Allow") | select((.Principal | type) == "object") |
        select((.Principal.Service | if type == "array" then . else [.] end | index($principal)) != null) |
        select((.Action | if type == "array" then . else [.] end | index("sts:AssumeRole")) != null)
      ] | length > 0
    ' <<<"$role" >/dev/null || die "Cannot verify trust for $principal in LabRole. Ask the instructor; IAM is never edited."
  done
  printf 'Using LabRole: %s\n' "$ROLE_ARN"
}

require_topic() {
  local topic tags
  if ! lookup topic NotFound sns get-topic-attributes --topic-arn "$TOPIC_ARN"; then
    die "SNS topic missing. Run setup_sns.sh first with the same region/prefix/email."
  fi
  tags=$(aws_cmd sns list-tags-for-resource --resource-arn "$TOPIC_ARN")
  require_owned "$(jq -c '.Tags | map({key:.Key,value:.Value}) | from_entries' <<<"$tags")" "$TOPIC_ARN"
}

check_subscription() {
  SUBSCRIPTIONS=$(aws_cmd sns list-subscriptions-by-topic --topic-arn "$TOPIC_ARN")
  jq -e --arg email "$EMAIL" 'all(.Subscriptions[]; .Protocol == "email" and .Endpoint == $email)' \
    <<<"$SUBSCRIPTIONS" >/dev/null || die "Topic has another endpoint. Use the original email or another --prefix."
  SNS_READY=false
  if jq -e 'any(.Subscriptions[]; .SubscriptionArn | startswith("arn:"))' <<<"$SUBSCRIPTIONS" >/dev/null; then
    SNS_READY=true
  fi
}

require_ready_topic() {
  require_topic
  check_subscription
  [[ "$SNS_READY" == true ]] || die "Run setup_sns.sh and confirm the email subscription before this step."
}

require_table() {
  local table tags
  if ! lookup table ResourceNotFoundException dynamodb describe-table --table-name "$TABLE_NAME"; then
    die "DynamoDB table missing. Run setup_dynamodb.sh first."
  fi
  tags=$(aws_cmd dynamodb list-tags-of-resource --resource-arn "$(jq -r '.Table.TableArn' <<<"$table")")
  require_owned "$(jq -c '.Tags | map({key:.Key,value:.Value}) | from_entries' <<<"$tags")" "$TABLE_NAME"
  jq -e '.Table.TableStatus == "ACTIVE" and
    .Table.KeySchema == [{AttributeName:"reminderId",KeyType:"HASH"}] and
    any(.Table.AttributeDefinitions[]; .AttributeName == "reminderId" and .AttributeType == "S")
  ' <<<"$table" >/dev/null || die "Reminder table is not ACTIVE or has an incompatible key."
}

deploy_function() {
  local name=$1 environment=$2 directory=$3 function existing=false log_group log_groups log_tags digest
  # Fix metadata so identical source produces the same deployment package on reruns.
  TZ=UTC touch -t 198001010000 "$directory/index.mjs"
  zip -q -X -j "$directory/function.zip" "$directory/index.mjs"
  digest=$(openssl dgst -sha256 -binary "$directory/function.zip" | openssl base64 -A)
  if lookup function ResourceNotFoundException lambda get-function --function-name "$name"; then
    require_owned "$(jq -c '.Tags // {}' <<<"$function")" "$name"
    [[ $(jq -r '.Configuration.PackageType' <<<"$function") == Zip ]] || die "Existing Lambda $name is not a Zip function."
    existing=true
  fi
  log_group="/aws/lambda/$name"
  log_groups=$(aws_cmd logs describe-log-groups --log-group-name-prefix "$log_group")
  if jq -e --arg name "$log_group" 'any(.logGroups[]; .logGroupName == $name)' <<<"$log_groups" >/dev/null; then
    log_tags=$(aws_cmd logs list-tags-log-group --log-group-name "$log_group")
    require_owned "$(jq -c '.tags // {}' <<<"$log_tags")" "$log_group"
    printf 'Log group already exists: %s\n' "$log_group"
  else
    aws_cmd logs create-log-group --log-group-name "$log_group" --tags "$TAGS_MAP"
    printf 'Log group created: %s\n' "$log_group"
  fi
  aws_cmd logs put-retention-policy --log-group-name "$log_group" --retention-in-days 7
  if [[ "$existing" == true ]]; then
    aws_cmd lambda wait function-active-v2 --function-name "$name"
    if [[ $(jq -r '.Configuration.LastUpdateStatus' <<<"$function") == InProgress ]]; then
      aws_cmd lambda wait function-updated-v2 --function-name "$name"
    fi
    function=$(aws_cmd lambda get-function --function-name "$name")
    if ! jq -e --arg role "$ROLE_ARN" --argjson env "$environment" '
      .Configuration | .Role == $role and .Runtime == "nodejs22.x" and
      .Handler == "index.handler" and .Timeout == 30 and .MemorySize == 128 and
      .Environment.Variables == $env.Variables
    ' <<<"$function" >/dev/null; then
      aws_cmd lambda update-function-configuration --function-name "$name" \
        --role "$ROLE_ARN" --runtime nodejs22.x --handler index.handler --timeout 30 \
        --memory-size 128 --environment "$environment" >/dev/null
      aws_cmd lambda wait function-updated-v2 --function-name "$name"
      printf 'Lambda configuration updated: %s\n' "$name"
    fi
    if [[ $(jq -r '.Configuration.CodeSha256' <<<"$function") != "$digest" ]]; then
      aws_cmd lambda update-function-code --function-name "$name" --zip-file "fileb://$directory/function.zip" >/dev/null
      aws_cmd lambda wait function-updated-v2 --function-name "$name"
      printf 'Lambda code updated: %s\n' "$name"
    else
      printf 'Lambda code already current: %s\n' "$name"
    fi
  else
    aws_cmd lambda create-function --function-name "$name" --role "$ROLE_ARN" \
      --runtime nodejs22.x --handler index.handler --timeout 30 --memory-size 128 \
      --environment "$environment" --zip-file "fileb://$directory/function.zip" --tags "$TAGS_MAP" >/dev/null
    aws_cmd lambda wait function-active-v2 --function-name "$name"
    printf 'Lambda created: %s\n' "$name"
  fi
  printf 'Lambda ARN: arn:%s:lambda:%s:%s:function:%s\n' "$PARTITION" "$REGION" "$ACCOUNT" "$name"
}

setup_lambda_component() {
  local tool sender_environment create_environment
  for tool in zip openssl touch; do
    command -v "$tool" >/dev/null || die "Missing CloudShell tool: $tool"
  done
  mkdir -p "$WORK_DIR/sender" "$WORK_DIR/create"
  cat >"$WORK_DIR/sender/index.mjs" <<'SENDER'
import { DynamoDBClient, GetItemCommand, UpdateItemCommand } from "@aws-sdk/client-dynamodb";
import { SNSClient, PublishCommand } from "@aws-sdk/client-sns";
const db = new DynamoDBClient({});
const sns = new SNSClient({ maxAttempts: 1 });
const tableName = process.env.TABLE_NAME;
async function handler(event, context) {
  if (!event || typeof event.reminderId !== "string" ||
      !/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(event.reminderId)) {
    throw new Error("Expected a reminderId UUID.");
  }
  const { reminderId } = event;
  const result = await db.send(new GetItemCommand({
    TableName: tableName, Key: { reminderId: { S: reminderId } }, ConsistentRead: true,
  }));
  const item = result.Item;
  if (!item) throw new Error("Reminder not found: " + reminderId);
  if (item.status?.S === "PUBLISHED") {
    return { reminderId, status: "PUBLISHED", skipped: true };
  }
  if (!["CREATING", "SCHEDULED", "SCHEDULE_UNKNOWN", "PUBLISH_FAILED"].includes(item.status?.S)) {
    throw new Error("Reminder is not eligible for publishing: " + reminderId);
  }
  const subject = item.subject?.S ?? ("Task Reminder - " + reminderId);
  const message = item.message?.S ?? [
    "Task Reminder: EventBridge Scheduler -> Lambda -> SNS -> Email",
    "Reminder ID: " + reminderId,
    "Scheduled (UTC): " + item.scheduledAtUtc.S,
    "Lambda execution (UTC): " + new Date().toISOString(),
    "Lambda request ID: " + context.awsRequestId,
  ].join("\n");
  let published;
  try {
    published = await sns.send(new PublishCommand({
      TopicArn: process.env.SNS_TOPIC_ARN, Subject: subject, Message: message,
    }));
  } catch (error) {
    try {
      await db.send(new UpdateItemCommand({
        TableName: tableName, Key: { reminderId: { S: reminderId } },
        UpdateExpression: "SET #status = :failed, lastError = :error",
        ConditionExpression: "attribute_exists(reminderId) AND #status <> :published",
        ExpressionAttributeNames: { "#status": "status" },
        ExpressionAttributeValues: {
          ":failed": { S: "PUBLISH_FAILED" }, ":published": { S: "PUBLISHED" },
          ":error": { S: String(error.message).slice(0, 1000) },
        },
      }));
    } catch (statusError) {
      console.error(JSON.stringify({ reminderId, operation: "UpdateFailure", error: statusError.message }));
    }
    throw error;
  }
  await db.send(new UpdateItemCommand({
    TableName: tableName, Key: { reminderId: { S: reminderId } },
    UpdateExpression: "SET #status = :published, publishedAt = :at, snsMessageId = :id REMOVE lastError",
    ConditionExpression: "attribute_exists(reminderId)",
    ExpressionAttributeNames: { "#status": "status" },
    ExpressionAttributeValues: {
      ":published": { S: "PUBLISHED" }, ":at": { S: new Date().toISOString() },
      ":id": { S: published.MessageId },
    },
  }));
  const record = { reminderId, status: "PUBLISHED", snsMessageId: published.MessageId,
    requestId: context.awsRequestId };
  console.log(JSON.stringify(record));
  return record;
}
export { handler };
SENDER
  cat >"$WORK_DIR/create/index.mjs" <<'CREATOR'
import { randomUUID } from "node:crypto";
import { DynamoDBClient, PutItemCommand, UpdateItemCommand, GetItemCommand } from "@aws-sdk/client-dynamodb";
import { SchedulerClient, CreateScheduleCommand, GetScheduleCommand } from "@aws-sdk/client-scheduler";
const db = new DynamoDBClient({});
const scheduler = new SchedulerClient({});
const tableName = process.env.TABLE_NAME;
const groupName = process.env.SCHEDULE_GROUP;
const senderArn = process.env.SENDER_FUNCTION_ARN;
const roleArn = process.env.SCHEDULER_ROLE_ARN;
const prefix = process.env.RESOURCE_PREFIX;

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
      TableName: tableName, Key: { reminderId: { S: reminderId } },
      UpdateExpression: expression, ConditionExpression: "#status = :creating",
      ExpressionAttributeNames: names, ExpressionAttributeValues: values,
    }));
    return status;
  } catch (err) {
    if (err.name !== "ConditionalCheckFailedException") throw err;
    const current = await db.send(new GetItemCommand({
      TableName: tableName, Key: { reminderId: { S: reminderId } }, ConsistentRead: true,
    }));
    if (!current.Item) throw new Error("Reminder disappeared during creation: " + reminderId);
    return current.Item.status.S;
  }
}

async function handler(event) {
  if (!event || typeof event !== "object" || Array.isArray(event)) {
    throw new Error("Expected an object containing optional subject, message and delayMinutes.");
  }
  if (Object.keys(event).some((key) => !["subject", "message", "delayMinutes"].includes(key))) {
    throw new Error("Only subject, message and delayMinutes are accepted.");
  }
  const { subject, message } = event;
  if (subject !== undefined && (typeof subject !== "string" ||
      !subject.trim() || [...subject].length >= 100 || /[\u0000-\u001f\u007f]/u.test(subject))) {
    throw new Error("subject must be non-empty, fewer than 100 characters and contain no control characters.");
  }
  if (message !== undefined && (typeof message !== "string" ||
      !message.trim() || Buffer.byteLength(message, "utf8") > 240 * 1024)) {
    throw new Error("message must be non-empty and at most 240 KiB in UTF-8.");
  }
  const delay = event.delayMinutes === undefined ? 1 : event.delayMinutes;
  if (!Number.isInteger(delay) || delay < 1 || delay > 60) {
    throw new Error("delayMinutes must be an integer from 1 to 60.");
  }
  const reminderId = randomUUID();
  const scheduleName = prefix + "-job-" + reminderId;
  const due = new Date((Math.floor((Date.now() + delay * 60000) / 60000) + 1) * 60000);
  const scheduledAtUtc = due.toISOString();
  const expression = "at(" + scheduledAtUtc.slice(0, 19) + ")";
  const item = {
    reminderId: { S: reminderId }, scheduledAtUtc: { S: scheduledAtUtc },
    scheduleName: { S: scheduleName }, status: { S: "CREATING" },
    createdAt: { S: new Date().toISOString() },
  };
  if (subject !== undefined) item.subject = { S: subject };
  if (message !== undefined) item.message = { S: message };
  await db.send(new PutItemCommand({
    TableName: tableName, Item: item,
    ConditionExpression: "attribute_not_exists(reminderId)",
  }));

  const target = {
    Arn: senderArn, RoleArn: roleArn, Input: JSON.stringify({ reminderId }),
    RetryPolicy: { MaximumEventAgeInSeconds: 300, MaximumRetryAttempts: 0 },
  };
  try {
    await scheduler.send(new CreateScheduleCommand({
      Name: scheduleName, GroupName: groupName, ClientToken: reminderId,
      Description: "Task Reminder " + reminderId,
      ScheduleExpression: expression, ScheduleExpressionTimezone: "UTC",
      FlexibleTimeWindow: { Mode: "OFF" }, State: "ENABLED",
      ActionAfterCompletion: "NONE", Target: target,
    }));
  } catch (error) {
    // A failed network response does not prove that CreateSchedule failed.
    let found = false;
    let absent = false;
    try {
      const existing = await scheduler.send(new GetScheduleCommand({
        Name: scheduleName, GroupName: groupName,
      }));
      found = existing.ScheduleExpression === expression &&
        existing.Target.Arn === senderArn && existing.Target.RoleArn === roleArn &&
        JSON.parse(existing.Target.Input).reminderId === reminderId;
    } catch (lookupError) {
      absent = lookupError.name === "ResourceNotFoundException";
      console.error(JSON.stringify({ reminderId, operation: "GetSchedule", error: lookupError.message }));
    }
    if (!found) {
      const definite = absent && ["ValidationException", "AccessDeniedException",
        "ResourceNotFoundException", "ServiceQuotaExceededException"].includes(error.name);
      const status = definite ? "SCHEDULE_FAILED" : "SCHEDULE_UNKNOWN";
      try { await setStatus(reminderId, status, error); }
      catch (statusError) {
        console.error(JSON.stringify({ reminderId, operation: "UpdateStatus", error: statusError.message }));
      }
      throw new Error("Reminder " + reminderId + ": " + status + "; " + error.message);
    }
  }
  let status;
  try { status = await setStatus(reminderId, "SCHEDULED"); }
  catch (error) {
    throw new Error("Schedule already created for reminder " + reminderId +
      " but status update failed; inspect the record before creating another reminder. " + error.message);
  }
  const result = { reminderId, scheduleName, scheduledAtUtc, status };
  console.log(JSON.stringify(result));
  return result;
}
export { handler };
CREATOR
  sender_environment=$(jq -cn --arg table "$TABLE_NAME" --arg topic "$TOPIC_ARN" \
    '{Variables:{TABLE_NAME:$table,SNS_TOPIC_ARN:$topic}}')
  create_environment=$(jq -cn --arg table "$TABLE_NAME" --arg group "$GROUP_NAME" \
    --arg sender "$SENDER_FUNCTION_ARN" --arg role "$ROLE_ARN" --arg prefix "$PREFIX" \
    '{Variables:{TABLE_NAME:$table,SCHEDULE_GROUP:$group,SENDER_FUNCTION_ARN:$sender,SCHEDULER_ROLE_ARN:$role,RESOURCE_PREFIX:$prefix}}')
  deploy_function "$SENDER_FUNCTION_NAME" "$sender_environment" "$WORK_DIR/sender"
  deploy_function "$CREATE_FUNCTION_NAME" "$create_environment" "$WORK_DIR/create"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  init_setup "$@"
  require_ready_topic
  require_table
  verify_role lambda.amazonaws.com scheduler.amazonaws.com
  setup_lambda_component
fi
