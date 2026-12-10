#!/usr/bin/env bash
# Create or reuse the SNS topic and the group's email subscription.
set -euo pipefail

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<HELP
Usage: bash scripts/$(basename -- "$0") [options]
  --email GROUP_EMAIL   Group email address (required)
  --region REGION       us-east-1 or us-west-2 (default: us-east-1)
  --prefix NAME         Resource prefix (default: task-reminder)
  --help                Show help without calling AWS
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
  TAGS_LIST=$(jq -cn --arg deployment "$PREFIX" '[{Key:"Project",Value:"TaskReminder"},{Key:"Deployment",Value:$deployment}]')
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
  local tags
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
    printf 'SNS topic already exists: %s\n' "$TOPIC_ARN"
  else
    aws_cmd sns create-topic --name "$TOPIC_NAME" --tags "$TAGS_LIST" >/dev/null
    printf 'SNS topic created: %s\n' "$TOPIC_ARN"
  fi
  require_topic
  check_subscription
  if [[ "$SNS_READY" != true ]]; then
    if [[ $(jq '.Subscriptions | length' <<<"$SUBSCRIPTIONS") == 0 ]]; then
      aws_cmd sns subscribe --topic-arn "$TOPIC_ARN" --protocol email \
        --notification-endpoint "$EMAIL" --return-subscription-arn >/dev/null
      printf 'Email subscription created: %s (pending confirmation).\n' "$EMAIL"
    else
      printf 'Email subscription already exists: %s (pending confirmation).\n' "$EMAIL"
    fi
  else
    printf 'Email subscription already confirmed: %s\n' "$EMAIL"
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  init_setup "$@"
  setup_sns_component
fi
