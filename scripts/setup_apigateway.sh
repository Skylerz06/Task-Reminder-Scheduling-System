#!/usr/bin/env bash
# Create/reuse an HTTP API and its default stage.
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

setup_apigateway_component() {
  local api_name apis matches count api api_id stage
  api_name="${PREFIX}-api"
  # Names are not unique in API Gateway. Check all pages and reject ambiguity.
  apis=$(aws_cmd apigatewayv2 get-apis)
  matches=$(jq -c --arg name "$api_name" '[.Items[]? | select(.Name == $name)]' <<<"$apis")
  count=$(jq 'length' <<<"$matches")
  if ((count > 1)); then
    die "Multiple APIs named $api_name. Resolve the ambiguity before rerunning; nothing was changed."
  elif ((count == 1)); then
    api_id=$(jq -r '.[0].ApiId' <<<"$matches")
    api=$(aws_cmd apigatewayv2 get-api --api-id "$api_id")
    require_owned "$(jq -c '.Tags // {}' <<<"$api")" "$api_name"
    [[ $(jq -r '.ProtocolType' <<<"$api") == HTTP ]] || die "Existing API is not HTTP; left unchanged."
    [[ $(jq -r '.ApiGatewayManaged // false' <<<"$api") == false ]] || die "API is managed by another service; left unchanged."
    [[ $(jq -r '.DisableExecuteApiEndpoint // false' <<<"$api") == false ]] || die "Existing API has its default endpoint disabled; left unchanged."
    printf 'HTTP API already exists: %s (%s).\n' "$api_name" "$api_id"
  else
    api=$(aws_cmd apigatewayv2 create-api --name "$api_name" --protocol-type HTTP \
      --description 'Task Reminder API' \
      --tags "$TAGS_MAP")
    api_id=$(jq -r '.ApiId' <<<"$api")
    printf 'HTTP API created: %s (%s).\n' "$api_name" "$api_id"
  fi

  if lookup stage NotFoundException apigatewayv2 get-stage --api-id "$api_id" --stage-name '$default'; then
    require_owned "$(jq -c '.Tags // {}' <<<"$stage")" "API $api_id stage \$default"
    [[ $(jq -r '.AutoDeploy' <<<"$stage") == true ]] || die "Existing default stage does not auto-deploy; left unchanged."
    printf 'Stage already exists: $default (API %s).\n' "$api_id"
  else
    aws_cmd apigatewayv2 create-stage --api-id "$api_id" --stage-name '$default' \
      --auto-deploy --tags "$TAGS_MAP" >/dev/null
    printf 'Stage created: $default (API %s, auto-deploy enabled).\n' "$api_id"
  fi
  printf 'API ID: %s\nAPI endpoint: %s\n' "$api_id" "$(jq -r '.ApiEndpoint' <<<"$api")"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  REQUIRE_EMAIL=false
  init_setup "$@"
  setup_apigateway_component
fi
