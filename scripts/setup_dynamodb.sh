#!/usr/bin/env bash
# Create or reuse the tagged, on-demand reminders table. No data is inserted.
set -euo pipefail

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<HELP
Usage: bash scripts/$(basename -- "$0") [options]
  --region REGION       us-east-1 or us-west-2 (default: us-east-1)
  --prefix NAME         Resource prefix (default: task-reminder)
  --help                Show help without calling AWS
HELP
}
init_setup() {
  export AWS_PAGER=""
  REGION="us-east-1" PREFIX="task-reminder"
  while (($#)); do
    case "$1" in
      --help|-h) usage; exit 0 ;;
      --region|--prefix)
        (($# >= 2)) || die "Missing value for $1"
        case "$1" in
          --region) REGION=$2 ;; --prefix) PREFIX=$2 ;;
        esac
        shift 2 ;;
      *) die "Unknown argument: $1 (see --help)" ;;
    esac
  done
  [[ "$REGION" == us-east-1 || "$REGION" == us-west-2 ]] || die "Use us-east-1 or us-west-2."
  [[ "$PREFIX" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,22}$ ]] || die "Prefix must be 1-23 characters, start with a letter or digit, and contain only letters, digits, _ or -."
  local tool
  for tool in aws jq mktemp; do
    command -v "$tool" >/dev/null || die "Missing CloudShell tool: $tool"
  done
  TMP_BASE=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
  WORK_DIR=$(mktemp -d "${TMP_BASE}/task-reminder.XXXXXXXX")
  trap cleanup_local EXIT
  trap 'printf "Setup stopped at line %s. Already-created AWS resources may remain; no rollback or IAM changes.\n" "$LINENO" >&2' ERR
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

setup_dynamodb_component() {
  local table_name="${PREFIX}-db" table tags arn status table_result
  if lookup table ResourceNotFoundException dynamodb describe-table --table-name "$table_name"; then
    arn=$(jq -r '.Table.TableArn' <<<"$table")
    tags=$(aws_cmd dynamodb list-tags-of-resource --resource-arn "$arn")
    require_owned "$(jq -c '.Tags | map({key:.Key,value:.Value}) | from_entries' <<<"$tags")" "$table_name"
    status=$(jq -r '.Table.TableStatus' <<<"$table")
    [[ "$status" != DELETING ]] || die "Table $table_name is being deleted; retry after deletion completes."
    table_result="already exists"
  else
    aws_cmd dynamodb create-table --table-name "$table_name" \
      --attribute-definitions '[{"AttributeName":"reminderId","AttributeType":"S"}]' \
      --key-schema '[{"AttributeName":"reminderId","KeyType":"HASH"}]' \
      --billing-mode PAY_PER_REQUEST --tags "$TAGS_LIST" >/dev/null
    table_result="created"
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
  printf 'DynamoDB table %s: %s\nARN: %s\n' "$table_result" "$table_name" "$arn"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  init_setup "$@"
  setup_dynamodb_component
fi
