#!/usr/bin/env bash
# Create/reuse only a Scheduler group and one-time test schedule.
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

require_function() {
  local fn
  if ! lookup fn ResourceNotFoundException lambda get-function --function-name "$FUNCTION_NAME"; then
    die "Lambda missing. Run setup_lambda.sh first."
  fi
  require_owned "$(jq -c '.Tags // {}' <<<"$fn")" "$FUNCTION_NAME"
}

load_group() {
  GROUP_EXISTS=false
  if lookup GROUP ResourceNotFoundException scheduler get-schedule-group --name "$GROUP_NAME"; then
    local tags
    tags=$(aws_cmd scheduler list-tags-for-resource --resource-arn "$(jq -r '.Arn' <<<"$GROUP")")
    require_owned "$(jq -c '.Tags | map({key:.Key,value:.Value}) | from_entries' <<<"$tags")" "$GROUP_NAME"
    [[ $(jq -r '.State' <<<"$GROUP") == ACTIVE ]] || die "Schedule group is not ACTIVE; retry after its transition completes."
    GROUP_EXISTS=true
  fi
}

find_existing_test() {
  TEST_EXISTS=false
  load_group
  if [[ "$GROUP_EXISTS" == true ]]; then
    if lookup SCHEDULE ResourceNotFoundException scheduler get-schedule \
      --name "$SCHEDULE_NAME" --group-name "$GROUP_NAME"; then
      jq -e --arg arn "$FUNCTION_ARN" --arg role "$ROLE_ARN" --arg id "$TEST_ID" '
        .Target.Arn == $arn and .Target.RoleArn == $role and
        (.Target.Input | fromjson | .kind == "smoke-test" and .testId == $id)
      ' <<<"$SCHEDULE" >/dev/null || die "Existing schedule does not match this test; left unchanged."
      TEST_EXISTS=true
    fi
  fi
}

print_existing_test() {
  printf 'Schedule already exists: %s\nSchedule group: %s\nExpression: %s\nState: %s\n' \
    "$SCHEDULE_NAME" "$GROUP_NAME" "$(jq -r '.ScheduleExpression' <<<"$SCHEDULE")" "$(jq -r '.State' <<<"$SCHEDULE")"
}

setup_scheduler_component() {
  find_existing_test
  if [[ "$TEST_EXISTS" == true ]]; then
    print_existing_test
    return 0
  fi
  if [[ "$GROUP_EXISTS" != true ]]; then
    aws_cmd scheduler create-schedule-group --name "$GROUP_NAME" --tags "$TAGS_LIST" >/dev/null
    printf 'Scheduler group created: %s\n' "$GROUP_NAME"
    # Bounded wait for the new group's service-side transition.
    local attempt state
    for attempt in {1..10}; do
      GROUP=$(aws_cmd scheduler get-schedule-group --name "$GROUP_NAME")
      state=$(jq -r '.State' <<<"$GROUP")
      [[ "$state" == ACTIVE ]] && break
      [[ "$state" != DELETING ]] || die "Group is being deleted; retry after it is gone."
      sleep 2
    done
    [[ "$state" == ACTIVE ]] || die "Group is not ACTIVE yet; rerun the same command later."
  fi
  DUE_EPOCH=$(( (($(date -u +%s) + DELAY * 60) / 60 + 1) * 60 ))
  DUE=$(date -u -d "@$DUE_EPOCH" +%Y-%m-%dT%H:%M:%S)
  INPUT=$(jq -cn --arg id "$TEST_ID" --arg due "${DUE}Z" '{kind:"smoke-test",testId:$id,scheduledAt:$due}')
  TARGET=$(jq -cn --arg arn "$FUNCTION_ARN" --arg role "$ROLE_ARN" --arg input "$INPUT" \
    '{Arn:$arn,RoleArn:$role,Input:$input,RetryPolicy:{MaximumEventAgeInSeconds:300,MaximumRetryAttempts:0}}')
  aws_cmd scheduler create-schedule --name "$SCHEDULE_NAME" --group-name "$GROUP_NAME" \
    --schedule-expression "at($DUE)" --schedule-expression-timezone UTC \
    --flexible-time-window '{"Mode":"OFF"}' --state ENABLED \
    --action-after-completion NONE --target "$TARGET" \
    --description "Task Reminder test ${TEST_ID}" >/dev/null
  printf 'Schedule created: %s\nScheduled time: %sZ (UTC)\n' "$SCHEDULE_NAME" "$DUE"
  printf 'Schedule group: %s\nTarget Lambda: %s\n' "$GROUP_NAME" "$FUNCTION_ARN"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  init_setup "$@"
  require_ready_topic
  verify_role scheduler.amazonaws.com
  require_function
  setup_scheduler_component
fi
