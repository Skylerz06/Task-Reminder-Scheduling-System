#!/usr/bin/env bash
# Deploy reminder creation and delivery Lambdas from src/.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd -P)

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
  for tool in aws jq mktemp zip openssl touch; do
    command -v "$tool" >/dev/null || die "Missing CloudShell tool: $tool"
  done
  [[ -f "$REPO_ROOT/src/reminder_api/index.mjs" ]] || die "Missing $REPO_ROOT/src/reminder_api/index.mjs"
  [[ -f "$REPO_ROOT/src/reminder_sender/index.mjs" ]] || die "Missing $REPO_ROOT/src/reminder_sender/index.mjs"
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
    ' <<<"$role" >/dev/null || die "Cannot verify trust for $principal in LabRole."
  done
  printf 'Using LabRole: %s\n' "$ROLE_ARN"
}

require_ready_topic() {
  local topic tags subs
  if ! lookup topic NotFound sns get-topic-attributes --topic-arn "$TOPIC_ARN"; then
    die "SNS topic missing. Run setup_sns.sh first."
  fi
  tags=$(aws_cmd sns list-tags-for-resource --resource-arn "$TOPIC_ARN")
  require_owned "$(jq -c '.Tags | map({key:.Key,value:.Value}) | from_entries' <<<"$tags")" "$TOPIC_ARN"
  subs=$(aws_cmd sns list-subscriptions-by-topic --topic-arn "$TOPIC_ARN")
  jq -e --arg email "$EMAIL" 'all(.Subscriptions[]; .Protocol == "email" and .Endpoint == $email)' \
    <<<"$subs" >/dev/null || die "Topic has another endpoint."
  jq -e 'any(.Subscriptions[]; .SubscriptionArn | startswith("arn:"))' \
    <<<"$subs" >/dev/null || die "Confirm the email subscription before running this step."
}

require_table() {
  local table tags
  if ! lookup table ResourceNotFoundException dynamodb describe-table --table-name "$TABLE_NAME"; then
    die "DynamoDB table missing. Run setup_dynamodb.sh first."
  fi
  tags=$(aws_cmd dynamodb list-tags-of-resource --resource-arn "$(jq -r '.Table.TableArn' <<<"$table")")
  require_owned "$(jq -c '.Tags | map({key:.Key,value:.Value}) | from_entries' <<<"$tags")" "$TABLE_NAME"
}

deploy_function() {
  local name=$1 environment=$2 src_dir=$3 build_dir=$4 function existing=false log_group log_groups log_tags digest
  mkdir -p "$build_dir"
  cp "$src_dir"/*.mjs "$build_dir/"
  TZ=UTC touch -t 198001010000 "$build_dir"/*.mjs
  (cd "$build_dir" && zip -q -X function.zip ./*.mjs)
  digest=$(openssl dgst -sha256 -binary "$build_dir/function.zip" | openssl base64 -A)

  if lookup function ResourceNotFoundException lambda get-function --function-name "$name"; then
    require_owned "$(jq -c '.Tags // {}' <<<"$function")" "$name"
    existing=true
  fi

  log_group="/aws/lambda/$name"
  log_groups=$(aws_cmd logs describe-log-groups --log-group-name-prefix "$log_group")
  if jq -e --arg name "$log_group" 'any(.logGroups[]; .logGroupName == $name)' <<<"$log_groups" >/dev/null; then
    log_tags=$(aws_cmd logs list-tags-log-group --log-group-name "$log_group")
    require_owned "$(jq -c '.tags // {}' <<<"$log_tags")" "$log_group"
  else
    aws_cmd logs create-log-group --log-group-name "$log_group" --tags "$TAGS_MAP" >/dev/null
  fi
  aws_cmd logs put-retention-policy --log-group-name "$log_group" --retention-in-days 7 >/dev/null

  if [[ "$existing" == true ]]; then
    aws_cmd lambda wait function-active-v2 --function-name "$name"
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
      aws_cmd lambda update-function-code --function-name "$name" --zip-file "fileb://$build_dir/function.zip" >/dev/null
      aws_cmd lambda wait function-updated-v2 --function-name "$name"
      printf 'Lambda code updated: %s\n' "$name"
    else
      printf 'Lambda code already current: %s\n' "$name"
    fi
  else
    aws_cmd lambda create-function --function-name "$name" --role "$ROLE_ARN" \
      --runtime nodejs22.x --handler index.handler --timeout 30 --memory-size 128 \
      --environment "$environment" --zip-file "fileb://$build_dir/function.zip" --tags "$TAGS_MAP" >/dev/null
    aws_cmd lambda wait function-active-v2 --function-name "$name"
    printf 'Lambda created: %s\n' "$name"
  fi
  printf 'Lambda ARN: arn:%s:lambda:%s:%s:function:%s\n' "$PARTITION" "$REGION" "$ACCOUNT" "$name"
}

setup_lambda_component() {
  local sender_env create_env
  sender_env=$(jq -cn --arg table "$TABLE_NAME" --arg topic "$TOPIC_ARN" \
    '{Variables:{TABLE_NAME:$table,SNS_TOPIC_ARN:$topic}}')
  create_env=$(jq -cn --arg table "$TABLE_NAME" --arg group "$GROUP_NAME" \
    --arg sender "$SENDER_FUNCTION_ARN" --arg role "$ROLE_ARN" --arg prefix "$PREFIX" \
    '{Variables:{TABLE_NAME:$table,SCHEDULE_GROUP:$group,SENDER_FUNCTION_ARN:$sender,SCHEDULER_ROLE_ARN:$role,RESOURCE_PREFIX:$prefix}}')
  deploy_function "$SENDER_FUNCTION_NAME" "$sender_env" "$REPO_ROOT/src/reminder_sender" "$WORK_DIR/sender"
  deploy_function "$CREATE_FUNCTION_NAME" "$create_env" "$REPO_ROOT/src/reminder_api" "$WORK_DIR/create"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  init_setup "$@"
  require_ready_topic
  require_table
  verify_role lambda.amazonaws.com scheduler.amazonaws.com
  setup_lambda_component
fi
