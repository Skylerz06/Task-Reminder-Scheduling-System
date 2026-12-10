#!/usr/bin/env bash
# Create/reuse only the smoke-test SNS topic and the group's email subscription.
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

setup_sns_component() {
  if lookup TOPIC NotFound sns get-topic-attributes --topic-arn "$TOPIC_ARN"; then
    require_topic
    printf 'SNS topic already exists: %s\n' "$TOPIC_ARN"
  else
    aws_cmd sns create-topic --name "$TOPIC_NAME" --tags "$TAGS_LIST" >/dev/null
    printf 'SNS topic created: %s\n' "$TOPIC_ARN"
  fi
  check_subscription
  if [[ "$SNS_READY" != true ]]; then
    if [[ $(jq '.Subscriptions | length' <<<"$SUBSCRIPTIONS") == 0 ]]; then
      aws_cmd sns subscribe --topic-arn "$TOPIC_ARN" --protocol email \
        --notification-endpoint "$EMAIL" --return-subscription-arn >/dev/null
      printf 'Email subscription created: %s (pending confirmation).\n' "$EMAIL"
    else
      printf 'Email subscription already exists: %s (pending confirmation).\n' "$EMAIL"
    fi
    printf 'Confirm the SNS subscription in %s before continuing.\n' "$EMAIL"
  else
    printf 'Email subscription already confirmed: %s\n' "$EMAIL"
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  init_setup "$@"
  setup_sns_component
fi
