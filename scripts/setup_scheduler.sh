#!/usr/bin/env bash
# Create the Scheduler group and invoke the creator Lambda to schedule a reminder.
set -euo pipefail

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<HELP
Usage: bash scripts/$(basename -- "$0") --email GROUP_EMAIL [options]
  --subject TEXT      Optional email subject
  --message TEXT      Optional email content
  --delay-minutes N   Delay, 1-60 minutes (default: 1)
  --region REGION     us-east-1 or us-west-2 (default: us-east-1)
  --prefix NAME       Resource prefix (default: task-reminder)
  --help              Show help

Each successful invocation creates a new reminder with an automatically generated ID.
Omitted subject/message use the diagnostic reminder content.
HELP
}

init_setup() {
  export AWS_PAGER=""
  EMAIL="" REGION="us-east-1" PREFIX="task-reminder" DELAY=1 SUBJECT="" MESSAGE="" SUBJECT_SET=false MESSAGE_SET=false
  while (($#)); do
    case "$1" in
      --help|-h) usage; exit 0 ;;
      --email|--region|--prefix|--subject|--message|--delay-minutes)
        (($# >= 2)) || die "Missing value for $1"
        case "$1" in
          --email) EMAIL=$2 ;; --region) REGION=$2 ;; --prefix) PREFIX=$2 ;;
          --subject) SUBJECT=$2; SUBJECT_SET=true ;; --message) MESSAGE=$2; MESSAGE_SET=true ;;
          --delay-minutes) DELAY=$2 ;;
        esac
        shift 2 ;;
      *) die "Unknown argument: $1 (see --help)" ;;
    esac
  done
  [[ "$REGION" == us-east-1 || "$REGION" == us-west-2 ]] || die "Use us-east-1 or us-west-2."
  [[ "$EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die "Provide --email with the group's address."
  [[ "$PREFIX" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,22}$ ]] || die "Prefix must be 1-23 characters, start with a letter or digit, and contain only letters, digits, _ or -."
  [[ "$DELAY" =~ ^[0-9]{1,2}$ ]] || die "Delay must be 1-60 minutes."
  DELAY=$((10#$DELAY))
  ((DELAY >= 1 && DELAY <= 60)) || die "Delay must be 1-60 minutes."
  local tool
  for tool in aws jq mktemp; do
    command -v "$tool" >/dev/null || die "Missing CloudShell tool: $tool"
  done
  TMP_BASE=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
  WORK_DIR=$(mktemp -d "${TMP_BASE}/task-reminder.XXXXXXXX")
  trap cleanup_local EXIT
  trap 'printf "Setup stopped at line %s. Already-created AWS resources may remain; no rollback or IAM changes.\n" "$LINENO" >&2' ERR
  if [[ "$SUBJECT_SET" == true ]]; then
    [[ "$SUBJECT" != *[[:cntrl:]]* ]] || die "Subject must not contain control characters."
    jq -ne --arg value "$SUBJECT" '$value | (test("\\S") and length < 100)' >/dev/null \
      || die "Subject must be non-empty, fewer than 100 characters and contain no control characters."
  fi
  if [[ "$MESSAGE_SET" == true ]]; then
    jq -ne --arg value "$MESSAGE" '$value | (test("\\S") and utf8bytelength <= 245760)' >/dev/null \
      || die "Message must be non-empty and at most 240 KiB in UTF-8."
  fi
  IDENTITY=$(aws_cmd sts get-caller-identity)
  ACCOUNT=$(jq -r '.Account' <<<"$IDENTITY")
  PARTITION=$(jq -r '.Arn | split(":")[1]' <<<"$IDENTITY")
  TOPIC_NAME="${PREFIX}-email"
  TOPIC_ARN="arn:${PARTITION}:sns:${REGION}:${ACCOUNT}:${TOPIC_NAME}"
  TAGS_LIST=$(jq -cn --arg deployment "$PREFIX" '[{Key:"Project",Value:"TaskReminder"},{Key:"Deployment",Value:$deployment}]')
  TABLE_NAME="${PREFIX}-db"
  CREATE_FUNCTION_NAME="${PREFIX}-create"
  SENDER_FUNCTION_NAME="${PREFIX}-sender"
  SENDER_FUNCTION_ARN="arn:${PARTITION}:lambda:${REGION}:${ACCOUNT}:function:${SENDER_FUNCTION_NAME}"
  GROUP_NAME="${PREFIX}-sg"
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

require_lambdas() {
  local name fn
  for name in "$CREATE_FUNCTION_NAME" "$SENDER_FUNCTION_NAME"; do
    if ! lookup fn ResourceNotFoundException lambda get-function --function-name "$name"; then
      die "Lambda $name is missing. Run setup_lambda.sh first."
    fi
    require_owned "$(jq -c '.Tags // {}' <<<"$fn")" "$name"
    jq -e --arg role "$ROLE_ARN" --arg table "$TABLE_NAME" '
      .Configuration | .Role == $role and .Runtime == "nodejs22.x" and
      .Handler == "index.handler" and .Environment.Variables.TABLE_NAME == $table and
      .State == "Active" and .LastUpdateStatus == "Successful"
    ' <<<"$fn" >/dev/null || die "Lambda $name is not ready or its configuration does not match."
    if [[ "$name" == "$CREATE_FUNCTION_NAME" ]]; then
      jq -e --arg group "$GROUP_NAME" --arg sender "$SENDER_FUNCTION_ARN" --arg role "$ROLE_ARN" --arg prefix "$PREFIX" '
        .Configuration.Environment.Variables |
        .SCHEDULE_GROUP == $group and .SENDER_FUNCTION_ARN == $sender and
        .SCHEDULER_ROLE_ARN == $role and .RESOURCE_PREFIX == $prefix
      ' <<<"$fn" >/dev/null || die "Creator configuration differs from this deployment."
    else
      [[ $(jq -r '.Configuration.Environment.Variables.SNS_TOPIC_ARN' <<<"$fn") == "$TOPIC_ARN" ]] \
        || die "Sender points to another SNS topic."
    fi
  done
}

setup_scheduler_group() {
  local group tags state attempt
  if lookup group ResourceNotFoundException scheduler get-schedule-group --name "$GROUP_NAME"; then
    tags=$(aws_cmd scheduler list-tags-for-resource --resource-arn "$(jq -r '.Arn' <<<"$group")")
    require_owned "$(jq -c '.Tags | map({key:.Key,value:.Value}) | from_entries' <<<"$tags")" "$GROUP_NAME"
    printf 'Scheduler group already exists: %s\n' "$GROUP_NAME"
  else
    aws_cmd scheduler create-schedule-group --name "$GROUP_NAME" --tags "$TAGS_LIST" >/dev/null
    printf 'Scheduler group created: %s\n' "$GROUP_NAME"
  fi
  for attempt in {1..10}; do
    if lookup group ResourceNotFoundException scheduler get-schedule-group --name "$GROUP_NAME"; then
      state=$(jq -r '.State' <<<"$group")
      [[ "$state" == ACTIVE ]] && return 0
      [[ "$state" != DELETING ]] || die "Scheduler group is being deleted."
    fi
    sleep 2
  done
  die "Scheduler group is not ACTIVE yet; rerun after the transition completes."
}

create_reminder() {
  local input invocation result
  input=$(jq -cn --argjson delay "$DELAY" --arg subject "$SUBJECT" --arg message "$MESSAGE" \
    --argjson has_subject "$SUBJECT_SET" --argjson has_message "$MESSAGE_SET" '
      {delayMinutes:$delay} +
      (if $has_subject then {subject:$subject} else {} end) +
      (if $has_message then {message:$message} else {} end)
    ')
  printf '%s' "$input" >"$WORK_DIR/request.json"
  if ! invocation=$(aws_cmd lambda invoke --function-name "$CREATE_FUNCTION_NAME" \
    --invocation-type RequestResponse --cli-binary-format raw-in-base64-out \
    --payload "file://$WORK_DIR/request.json" "$WORK_DIR/response.json"); then
    die "Invocation outcome is unknown: the creator may already have scheduled a reminder. Inspect creator logs and DynamoDB before rerunning."
  fi
  if jq -e '.FunctionError != null' <<<"$invocation" >/dev/null; then
    jq -r '.errorMessage // .' "$WORK_DIR/response.json" >&2
    die "Reminder creation failed. Inspect the reported reminder ID before creating another reminder."
  fi
  [[ $(jq -r '.StatusCode' <<<"$invocation") == 200 ]] || die "Lambda invocation did not complete successfully."
  result=$(<"$WORK_DIR/response.json")
  jq -e --arg prefix "$PREFIX" '
    (.reminderId | type == "string") and
    (.reminderId | test("^[0-9a-f-]{36}$")) and
    .scheduleName == ($prefix + "-job-" + .reminderId) and
    (.scheduledAtUtc | type == "string") and
    (.status | type == "string")
  ' <<<"$result" >/dev/null || die "Creator returned an unexpected response; inspect it before retrying."
  printf 'Reminder created: %s\nSchedule created: %s\nScheduled time: %s\nStatus: %s\n' \
    "$(jq -r '.reminderId' <<<"$result")" "$(jq -r '.scheduleName' <<<"$result")" \
    "$(jq -r '.scheduledAtUtc' <<<"$result")" "$(jq -r '.status' <<<"$result")"
  printf 'DynamoDB table: %s\nScheduler group: %s\nTarget Lambda: %s\n' "$TABLE_NAME" "$GROUP_NAME" "$SENDER_FUNCTION_ARN"
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  init_setup "$@"
  require_ready_topic
  require_table
  verify_role scheduler.amazonaws.com
  require_lambdas
  setup_scheduler_group
  create_reminder
fi
