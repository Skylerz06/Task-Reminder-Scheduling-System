#!/usr/bin/env bash
# Provision an S3 static website bucket and deploy web/ with API Gateway config.
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd -P)

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<HELP
Usage: bash scripts/$(basename -- "$0") [options]
  --region REGION         us-east-1 or us-west-2 (default: us-east-1)
  --prefix NAME           Resource prefix (default: task-reminder)
  --api-endpoint URL      Override API Gateway endpoint (optional)
  --help                  Show help
HELP
}

export AWS_PAGER=""
REGION="us-east-1"
PREFIX="task-reminder"
API_ENDPOINT=""

while (($#)); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --region|--prefix|--api-endpoint)
      (($# >= 2)) || die "Missing value for $1"
      case "$1" in
        --region) REGION=$2 ;;
        --prefix) PREFIX=$2 ;;
        --api-endpoint) API_ENDPOINT=$2 ;;
      esac
      shift 2 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

[[ "$REGION" == us-east-1 || "$REGION" == us-west-2 ]] || die "Use us-east-1 or us-west-2."
[[ -f "$REPO_ROOT/web/index.html" ]] || die "Missing $REPO_ROOT/web/index.html"

aws_cmd() { aws --region "$REGION" --no-cli-pager "$@" --output json; }

IDENTITY=$(aws_cmd sts get-caller-identity)
ACCOUNT=$(jq -r '.Account' <<<"$IDENTITY")
PREFIX_LOWER=$(printf '%s' "$PREFIX" | tr '[:upper:]' '[:lower:]' | tr '_' '-')
BUCKET="${PREFIX_LOWER}-web-${ACCOUNT}-${REGION}"

if [[ -z "$API_ENDPOINT" ]]; then
  API_NAME="${PREFIX}-api"
  APIS=$(aws_cmd apigatewayv2 get-apis)
  API_ENDPOINT=$(jq -r --arg name "$API_NAME" '.Items[]? | select(.Name == $name) | .ApiEndpoint' <<<"$APIS" | head -n 1)
  [[ -n "$API_ENDPOINT" ]] || die "API Gateway $API_NAME not found. Run setup_apigateway.sh first or pass --api-endpoint."
fi

DST_TZ="America/New_York"
if [[ "$REGION" == "us-west-2" ]]; then
  DST_TZ="America/Los_Angeles"
fi

printf 'Account: %s | Region: %s | Bucket: %s | DST TZ: %s\n' "$ACCOUNT" "$REGION" "$BUCKET" "$DST_TZ"
printf 'API Endpoint: %s\n' "$API_ENDPOINT"

if aws --region "$REGION" --no-cli-pager s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1; then
  printf 'S3 bucket already exists: %s\n' "$BUCKET"
else
  if [[ "$REGION" == "us-east-1" ]]; then
    aws_cmd s3api create-bucket --bucket "$BUCKET" >/dev/null
  else
    aws_cmd s3api create-bucket --bucket "$BUCKET" \
      --create-bucket-configuration "LocationConstraint=$REGION" >/dev/null
  fi
  printf 'S3 bucket created: %s\n' "$BUCKET"
fi

TAGGING_JSON=$(jq -cn --arg deployment "$PREFIX" \
  '{TagSet:[{Key:"Project",Value:"TaskReminder"},{Key:"Deployment",Value:$deployment}]}')
aws_cmd s3api put-bucket-tagging --bucket "$BUCKET" --tagging "$TAGGING_JSON" >/dev/null

aws_cmd s3api put-public-access-block --bucket "$BUCKET" \
  --public-access-block-configuration \
  'BlockPublicAcls=false,IgnorePublicAcls=false,BlockPublicPolicy=false,RestrictPublicBuckets=false' >/dev/null

aws_cmd s3api put-bucket-website --bucket "$BUCKET" \
  --website-configuration '{"IndexDocument":{"Suffix":"index.html"},"ErrorDocument":{"Key":"index.html"}}' >/dev/null

POLICY_JSON=$(jq -cn --arg bucket "$BUCKET" '{
  Version: "2012-10-17",
  Statement: [{
    Sid: "PublicReadGetObject",
    Effect: "Allow",
    Principal: "*",
    Action: "s3:GetObject",
    Resource: ("arn:aws:s3:::" + $bucket + "/*")
  }]
}')
aws_cmd s3api put-bucket-policy --bucket "$BUCKET" --policy "$POLICY_JSON" >/dev/null

jq -n --arg url "$API_ENDPOINT" --arg region "$REGION" --arg dst "$DST_TZ" \
  '"window.APP_CONFIG = " + ({apiBaseUrl: $url, region: $region, dstTimezone: $dst} | tojson) + ";"' \
  -r > "$REPO_ROOT/web/config.js"
printf 'Generated web/config.js\n'

aws --region "$REGION" --no-cli-pager s3 sync "$REPO_ROOT/web/" "s3://${BUCKET}/" \
  --delete --exclude ".gitkeep" --cache-control "no-cache"

WEBSITE_URL="http://${BUCKET}.s3-website-${REGION}.amazonaws.com"
printf '\nS3 Website URL: %s\n' "$WEBSITE_URL"
