#!/usr/bin/env bash
# Create/reuse only the smoke-test Lambda and its tagged log group.
set -euo pipefail

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<HELP
Usage: bash scripts/$(basename -- "$0") [options]
  --email GROUP_EMAIL   Required for SNS/Lambda/Scheduler; not needed for DynamoDB/API
  --region REGION       us-east-1 or us-west-2 (default: us-east-1)
  --prefix NAME         Resource prefix (default: task-reminder-dev)
  --test-id ID          Stable test ID (default: smoke-001)
  --delay-minutes N     Delay, 1-60 minutes (default: 1)
  --help                Show help without calling AWS

Email test: setup_sns.sh -> confirm email -> setup_lambda.sh -> setup_scheduler.sh
Independent setup: setup_dynamodb.sh and setup_apigateway.sh.
Use the SAME region/prefix/email across steps. A NEW test ID requests a new test.
Only use the group's own email. No IAM changes or automatic AWS cleanup.
HELP
}

init_setup() {
  export AWS_PAGER=""
  EMAIL="" REGION="us-east-1" PREFIX="task-reminder-dev" TEST_ID="smoke-001" DELAY=1
  while (($#)); do
    case "$1" in
      --help|-h) usage; exit 0 ;;
      --email|--region|--prefix|--test-id|--delay-minutes)
        (($# >= 2)) || die "Missing value for $1"
        case "$1" in
          --email) EMAIL=$2 ;; --region) REGION=$2 ;; --prefix) PREFIX=$2 ;;
          --test-id) TEST_ID=$2 ;; --delay-minutes) DELAY=$2 ;;
        esac
        shift 2 ;;
      *) die "Unknown argument: $1 (see --help)" ;;
    esac
  done
  [[ "$REGION" == us-east-1 || "$REGION" == us-west-2 ]] || die "Use us-east-1 or us-west-2."
  if [[ "${REQUIRE_EMAIL:-true}" == true || -n "$EMAIL" ]]; then
    [[ "$EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die "Provide --email with the group's address."
  fi
  [[ "$PREFIX" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$ ]] || die "Prefix: 1-32 letters, digits, _ or -."
  [[ "$TEST_ID" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,15}$ ]] || die "Test ID: 1-16 letters, digits, _ or -."
  [[ "$DELAY" =~ ^[0-9]{1,2}$ ]] || die "Delay must be 1-60 minutes."
  DELAY=$((10#$DELAY))
  ((DELAY >= 1 && DELAY <= 60)) || die "Delay must be 1-60 minutes."
  local tool
  for tool in aws jq date mktemp; do
    command -v "$tool" >/dev/null || die "Missing CloudShell tool: $tool"
  done
  TMP_BASE=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
  WORK_DIR=$(mktemp -d "${TMP_BASE}/task-reminder.XXXXXXXX")
  trap cleanup_local EXIT
  trap 'printf "Setup stopped at line %s. Already-created AWS resources may remain; no rollback or IAM changes.\n" "$LINENO" >&2' ERR
  IDENTITY=$(aws_cmd sts get-caller-identity)
  ACCOUNT=$(jq -r '.Account' <<<"$IDENTITY")
  PARTITION=$(jq -r '.Arn | split(":")[1]' <<<"$IDENTITY")
  TAGS_MAP=$(jq -cn --arg deployment "$PREFIX" \
    '{Project:"TaskReminder",Deployment:$deployment}')
  TAGS_LIST=$(jq -c 'to_entries | map({Key:.key,Value:.value})' <<<"$TAGS_MAP")
  TOPIC_NAME="${PREFIX}-smoke-email"
  TOPIC_ARN="arn:${PARTITION}:sns:${REGION}:${ACCOUNT}:${TOPIC_NAME}"
  FUNCTION_NAME="${PREFIX}-smoke-sender"
  FUNCTION_ARN="arn:${PARTITION}:lambda:${REGION}:${ACCOUNT}:function:${FUNCTION_NAME}"
  LOG_GROUP="/aws/lambda/${FUNCTION_NAME}"
  GROUP_NAME="${PREFIX}-smoke"
  SCHEDULE_NAME="${PREFIX}-${TEST_ID}"
  printf 'Account: %s | Region: %s | Prefix: %s\n' "$ACCOUNT" "$REGION" "$PREFIX"
  if [[ -n "$EMAIL" ]]; then
    printf 'Recipient: %s | Test: %s\n' "$EMAIL" "$TEST_ID"
  fi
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

setup_lambda_component() {
  command -v zip >/dev/null || die "Missing CloudShell tool: zip"
  FUNCTION_EXISTS=false
  if lookup FUNCTION ResourceNotFoundException lambda get-function --function-name "$FUNCTION_NAME"; then
    require_owned "$(jq -c '.Tags // {}' <<<"$FUNCTION")" "$FUNCTION_NAME"
    [[ $(jq -r '.Configuration.PackageType' <<<"$FUNCTION") == Zip ]] || die "Existing Lambda is not a Zip function."
    jq -e --arg role "$ROLE_ARN" --arg topic "$TOPIC_ARN" '
      .Configuration | .Role == $role and .Runtime == "nodejs22.x" and
      .Handler == "index.handler" and .Environment.Variables.SNS_TOPIC_ARN == $topic
    ' <<<"$FUNCTION" >/dev/null || die "Existing Lambda configuration differs; left unchanged. Review it before scheduling a test."
    FUNCTION_EXISTS=true
  fi
  # Prepare logs before a function can be invoked; never adopt an untagged group.
  LOG_GROUPS=$(aws_cmd logs describe-log-groups --log-group-name-prefix "$LOG_GROUP")
  if jq -e --arg name "$LOG_GROUP" 'any(.logGroups[]; .logGroupName == $name)' <<<"$LOG_GROUPS" >/dev/null; then
    LOG_TAGS=$(aws_cmd logs list-tags-log-group --log-group-name "$LOG_GROUP")
    require_owned "$(jq -c '.tags // {}' <<<"$LOG_TAGS")" "$LOG_GROUP"
    printf 'Log group already exists: %s\n' "$LOG_GROUP"
  else
    aws_cmd logs create-log-group --log-group-name "$LOG_GROUP" --tags "$TAGS_MAP"
    printf 'Log group created: %s\n' "$LOG_GROUP"
  fi
  aws_cmd logs put-retention-policy --log-group-name "$LOG_GROUP" --retention-in-days 7
  printf 'Log retention: %s (7 days).\n' "$LOG_GROUP"

  if [[ "$FUNCTION_EXISTS" == true ]]; then
    aws_cmd lambda wait function-active-v2 --function-name "$FUNCTION_NAME"
    printf 'Lambda already exists: %s\nARN: %s\n' "$FUNCTION_NAME" "$FUNCTION_ARN"
    return 0
  fi

  # All Lambda code stays embedded in this shell script, not a separate source file.
  cat >"$WORK_DIR/index.mjs" <<'LAMBDA'
import { SNSClient, PublishCommand } from "@aws-sdk/client-sns";
const sns = new SNSClient({});
export const handler = async (event, context) => {
  if (event?.kind !== "smoke-test" || !event.testId) {
    throw new Error("Expected a smoke-test event with testId");
  }
  const result = await sns.send(new PublishCommand({
    TopicArn: process.env.SNS_TOPIC_ARN,
    Subject: `Task Reminder - Test ${event.testId}`,
    Message: [
      "Connectivity test: EventBridge Scheduler -> Lambda -> SNS -> Email",
      `Test ID: ${event.testId}`,
      `Scheduled (UTC): ${event.scheduledAt}`,
      `Lambda execution (UTC): ${new Date().toISOString()}`,
      `Lambda request ID: ${context.awsRequestId}`,
    ].join("\n"),
  }));
  const record = { status: "PUBLISHED", testId: event.testId,
    snsMessageId: result.MessageId, requestId: context.awsRequestId };
  console.log(JSON.stringify(record));
  return record;
};
LAMBDA
  zip -q -j "$WORK_DIR/function.zip" "$WORK_DIR/index.mjs"
  ENVIRONMENT=$(jq -cn --arg arn "$TOPIC_ARN" '{Variables:{SNS_TOPIC_ARN:$arn}}')
  aws_cmd lambda create-function --function-name "$FUNCTION_NAME" \
    --role "$ROLE_ARN" --runtime nodejs22.x --handler index.handler \
    --timeout 20 --memory-size 128 --environment "$ENVIRONMENT" \
    --zip-file "fileb://$WORK_DIR/function.zip" --tags "$TAGS_MAP" >/dev/null
  aws_cmd lambda wait function-active-v2 --function-name "$FUNCTION_NAME"
  printf 'Lambda created: %s\nARN: %s\n' "$FUNCTION_NAME" "$FUNCTION_ARN"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  init_setup "$@"
  require_ready_topic
  verify_role lambda.amazonaws.com
  setup_lambda_component
fi
