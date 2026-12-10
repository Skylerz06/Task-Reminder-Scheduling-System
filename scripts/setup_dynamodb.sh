#!/usr/bin/env bash
# Create or reuse the tagged, on-demand reminders table. No data is inserted.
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

setup_dynamodb_component() {
  local table_name="${PREFIX}-reminders" table tags arn status
  if lookup table ResourceNotFoundException dynamodb describe-table --table-name "$table_name"; then
    arn=$(jq -r '.Table.TableArn' <<<"$table")
    tags=$(aws_cmd dynamodb list-tags-of-resource --resource-arn "$arn")
    require_owned "$(jq -c '.Tags | map({key:.Key,value:.Value}) | from_entries' <<<"$tags")" "$table_name"
    status=$(jq -r '.Table.TableStatus' <<<"$table")
    [[ "$status" != DELETING ]] || die "Table $table_name is being deleted; retry after deletion completes."
    printf 'DynamoDB table already exists: %s\n' "$table_name"
  else
    aws_cmd dynamodb create-table --table-name "$table_name" \
      --attribute-definitions '[{"AttributeName":"reminderId","AttributeType":"S"}]' \
      --key-schema '[{"AttributeName":"reminderId","KeyType":"HASH"}]' \
      --billing-mode PAY_PER_REQUEST --tags "$TAGS_LIST" >/dev/null
    printf 'DynamoDB table created: %s\n' "$table_name"
  fi

  aws_cmd dynamodb wait table-exists --table-name "$table_name"
  table=$(aws_cmd dynamodb describe-table --table-name "$table_name")
  jq -e '
    .Table.TableStatus == "ACTIVE" and
    .Table.KeySchema == [{AttributeName:"reminderId",KeyType:"HASH"}] and
    (.Table.AttributeDefinitions | any(.AttributeName == "reminderId" and .AttributeType == "S")) and
    .Table.BillingModeSummary.BillingMode == "PAY_PER_REQUEST"
  ' <<<"$table" >/dev/null || die "Table $table_name is not ACTIVE or has incompatible key schema, key type, or billing mode; no changes made to it."
  arn=$(jq -r '.Table.TableArn' <<<"$table")
  printf 'DynamoDB table: %s\nARN: %s\nBilling: PAY_PER_REQUEST; partition key: reminderId (String).\n' "$table_name" "$arn"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  REQUIRE_EMAIL=false
  init_setup "$@"
  setup_dynamodb_component
fi
