#!/usr/bin/env bash
# Create/reuse HTTP API, configure CORS, wire routes to Create and Sender Lambdas.
set -euo pipefail

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<HELP
Usage: bash scripts/$(basename -- "$0") [options]
  --region REGION   us-east-1 or us-west-2 (default: us-east-1)
  --prefix NAME     Resource prefix (default: task-reminder)
  --help            Show help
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
  [[ "$PREFIX" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,22}$ ]] || die "Invalid prefix."
  for tool in aws jq mktemp; do
    command -v "$tool" >/dev/null || die "Missing tool: $tool"
  done
  TMP_BASE=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
  WORK_DIR=$(mktemp -d "${TMP_BASE}/task-reminder.XXXXXXXX")
  trap cleanup_local EXIT
  IDENTITY=$(aws_cmd sts get-caller-identity)
  ACCOUNT=$(jq -r '.Account' <<<"$IDENTITY")
  PARTITION=$(jq -r '.Arn | split(":")[1]' <<<"$IDENTITY")
  TAGS_MAP=$(jq -cn --arg deployment "$PREFIX" '{Project:"TaskReminder",Deployment:$deployment}')
  CREATE_FN="${PREFIX}-create"
  SENDER_FN="${PREFIX}-sender"
  CREATE_ARN="arn:${PARTITION}:lambda:${REGION}:${ACCOUNT}:function:${CREATE_FN}"
  SENDER_ARN="arn:${PARTITION}:lambda:${REGION}:${ACCOUNT}:function:${SENDER_FN}"
  CORS_CONFIG='{"AllowOrigins":["*"],"AllowMethods":["GET","POST","PUT","PATCH","DELETE","OPTIONS"],"AllowHeaders":["content-type","idempotency-key"],"MaxAge":300}'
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
  die "AWS operation failed."
}

require_owned() {
  local actual=$1 resource=$2
  jq -e --arg prefix "$PREFIX" '.Project == "TaskReminder" and .Deployment == $prefix' \
    <<<"$actual" >/dev/null || die "Refusing to modify $resource: Project/Deployment tags do not match."
}

require_lambdas() {
  local fn data
  for fn in "$CREATE_FN" "$SENDER_FN"; do
    lookup data ResourceNotFoundException lambda get-function --function-name "$fn" \
      || die "Lambda $fn not found. Run setup_lambda.sh first."
    require_owned "$(jq -c '.Tags // {}' <<<"$data")" "$fn"
  done
}

ensure_integration() {
  local api_id=$1 target_arn=$2 integrations existing_id created
  integrations=$(aws_cmd apigatewayv2 get-integrations --api-id "$api_id")
  existing_id=$(jq -r --arg uri "$target_arn" \
    '.Items[]? | select(.IntegrationType == "AWS_PROXY" and .IntegrationUri == $uri) | .IntegrationId' \
    <<<"$integrations" | head -n 1)
  if [[ -n "$existing_id" ]]; then
    printf '%s' "$existing_id"
    return 0
  fi
  created=$(aws_cmd apigatewayv2 create-integration \
    --api-id "$api_id" \
    --integration-type AWS_PROXY \
    --integration-uri "$target_arn" \
    --payload-format-version 2.0 \
    --integration-method POST)
  jq -r '.IntegrationId' <<<"$created"
}

ensure_route() {
  local api_id=$1 route_key=$2 integration_id=$3 routes route_id target
  target="integrations/${integration_id}"
  routes=$(aws_cmd apigatewayv2 get-routes --api-id "$api_id")
  route_id=$(jq -r --arg key "$route_key" \
    '.Items[]? | select(.RouteKey == $key) | .RouteId' <<<"$routes" | head -n 1)
  if [[ -n "$route_id" ]]; then
    aws_cmd apigatewayv2 update-route --api-id "$api_id" --route-id "$route_id" --target "$target" >/dev/null
    printf 'Route updated: %s -> %s\n' "$route_key" "$target"
  else
    aws_cmd apigatewayv2 create-route --api-id "$api_id" --route-key "$route_key" --target "$target" >/dev/null
    printf 'Route created: %s -> %s\n' "$route_key" "$target"
  fi
}

grant_invoke_permission() {
  local fn_name=$1 api_id=$2 sid source_arn
  sid="${PREFIX}-apigw-invoke-${api_id}"
  source_arn="arn:${PARTITION}:execute-api:${REGION}:${ACCOUNT}:${api_id}/*/*"
  aws --region "$REGION" --no-cli-pager lambda remove-permission \
    --function-name "$fn_name" --statement-id "$sid" >/dev/null 2>&1 || true
  aws_cmd lambda add-permission \
    --function-name "$fn_name" \
    --statement-id "$sid" \
    --action lambda:InvokeFunction \
    --principal apigateway.amazonaws.com \
    --source-arn "$source_arn" >/dev/null
  printf 'Invoke permission granted: API %s -> %s\n' "$api_id" "$fn_name"
}

setup_apigateway_component() {
  local api_name apis matches count api api_id endpoint stage create_int_id sender_int_id
  api_name="${PREFIX}-api"
  apis=$(aws_cmd apigatewayv2 get-apis)
  matches=$(jq -c --arg name "$api_name" '[.Items[]? | select(.Name == $name)]' <<<"$apis")
  count=$(jq 'length' <<<"$matches")

  if ((count > 1)); then
    die "Multiple APIs named $api_name found."
  elif ((count == 1)); then
    api_id=$(jq -r '.[0].ApiId' <<<"$matches")
    api=$(aws_cmd apigatewayv2 get-api --api-id "$api_id")
    require_owned "$(jq -c '.Tags // {}' <<<"$api")" "$api_name"
    api=$(aws_cmd apigatewayv2 update-api --api-id "$api_id" --cors-configuration "$CORS_CONFIG")
    printf 'HTTP API updated (CORS): %s (%s)\n' "$api_name" "$api_id"
  else
    api=$(aws_cmd apigatewayv2 create-api \
      --name "$api_name" \
      --protocol-type HTTP \
      --description 'Task Reminder API' \
      --cors-configuration "$CORS_CONFIG" \
      --tags "$TAGS_MAP")
    api_id=$(jq -r '.ApiId' <<<"$api")
    printf 'HTTP API created: %s (%s)\n' "$api_name" "$api_id"
  fi

  if lookup stage NotFoundException apigatewayv2 get-stage --api-id "$api_id" --stage-name '$default'; then
    require_owned "$(jq -c '.Tags // {}' <<<"$stage")" "API $api_id stage \$default"
    printf 'Stage already exists: $default\n'
  else
    aws_cmd apigatewayv2 create-stage --api-id "$api_id" --stage-name '$default' \
      --auto-deploy --tags "$TAGS_MAP" >/dev/null
    printf 'Stage created: $default (auto-deploy enabled)\n'
  fi

  create_int_id=$(ensure_integration "$api_id" "$CREATE_ARN")
  sender_int_id=$(ensure_integration "$api_id" "$SENDER_ARN")
  printf 'Integration (%s): %s\n' "$CREATE_FN" "$create_int_id"
  printf 'Integration (%s): %s\n' "$SENDER_FN" "$sender_int_id"

  ensure_route "$api_id" "POST /reminders" "$create_int_id"
  ensure_route "$api_id" "GET /reminders" "$create_int_id"
  ensure_route "$api_id" "GET /reminders/{reminderId}" "$create_int_id"
  ensure_route "$api_id" "PUT /reminders/{reminderId}" "$create_int_id"
  ensure_route "$api_id" "DELETE /reminders/{reminderId}" "$create_int_id"
  ensure_route "$api_id" "POST /reminders/{reminderId}/send" "$sender_int_id"

  grant_invoke_permission "$CREATE_FN" "$api_id"
  grant_invoke_permission "$SENDER_FN" "$api_id"

  endpoint=$(jq -r '.ApiEndpoint' <<<"$api")
  printf '\nAPI ID: %s\nAPI Endpoint: %s\n' "$api_id" "$endpoint"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  init_setup "$@"
  require_lambdas
  setup_apigateway_component
fi
