#!/usr/bin/env bash
# Run all verification suites (syntax, API/DST/concurrency, overdue SLA alarm, and 20-reminder scale/latency)
# and export a single consolidated, redacted test output file.
set -euo pipefail

export AWS_PAGER=''
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}"
STACK="task-reminder"
OUTPUT_FILE="docs/test-outputs/test-output.txt"
COUNT=20
SPREAD_MINUTES=120
START_DELAY_MINUTES=2
SLA_SECONDS=300
POLL_SECONDS=15
SKIP_ALARM=false
RESUME_FILE=""

usage() {
  cat <<HELP
Usage: bash tests/$(basename -- "$0") [options]
  --region REGION            us-east-1 or us-west-2 (default: $REGION)
  --stack NAME               CloudFormation stack name (default: $STACK)
  --output PATH              Single consolidated output file (default: $OUTPUT_FILE)
  --count N                  Number of reminders for scale test (default: $COUNT)
  --spread-minutes M         Window in minutes for scale test (default: $SPREAD_MINUTES)
  --start-delay-minutes D    Delay in minutes before 1st scale reminder (default: $START_DELAY_MINUTES)
  --sla-seconds S            Max allowed latency in seconds (default: $SLA_SECONDS)
  --poll-seconds P           Poll interval in seconds (default: $POLL_SECONDS)
  --skip-alarm               Skip tests/test_alarm.sh overdue
  --resume PATH              Resume scale test from an existing state JSON file
  --help                     Show help
HELP
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --region) REGION=$2; shift 2 ;;
    --stack) STACK=$2; shift 2 ;;
    --output) OUTPUT_FILE=$2; shift 2 ;;
    --count) COUNT=$2; shift 2 ;;
    --spread-minutes) SPREAD_MINUTES=$2; shift 2 ;;
    --start-delay-minutes) START_DELAY_MINUTES=$2; shift 2 ;;
    --sla-seconds) SLA_SECONDS=$2; shift 2 ;;
    --poll-seconds) POLL_SECONDS=$2; shift 2 ;;
    --skip-alarm) SKIP_ALARM=true; shift ;;
    --resume) RESUME_FILE=$2; shift 2 ;;
    *) echo "Unknown option: $1 (see --help)" >&2; exit 1 ;;
  esac
done

for cmd in aws jq node git; do
  command -v "$cmd" >/dev/null || { echo "Missing required command: $cmd" >&2; exit 1; }
done

cd "$(git rev-parse --show-toplevel)"
mkdir -p "$(dirname -- "$OUTPUT_FILE")"

# Resolve stack outputs
OUTPUTS=$(aws cloudformation describe-stacks --region "$REGION" --stack-name "$STACK" \
  --query 'Stacks[0].Outputs' --output json)
stack_out() { jq -er --arg key "$1" '.[] | select(.OutputKey == $key) | .OutputValue' <<<"$OUTPUTS"; }

API_ENDPOINT=$(stack_out ApiEndpoint)
CLIENT_ID=$(stack_out ClientId)
USER_POOL_ID=$(stack_out UserPoolId)
COMMIT_SHA=$(git rev-parse --short HEAD)
BRANCH_NAME=$(git branch --show-current || echo "detached")

# Authenticate via Cognito cicd-test-user (same mechanism as scripts/deploy.sh) if ACCESS_TOKEN not provided
ACCESS_TOKEN="${ACCESS_TOKEN:-}"
REFRESH_TOKEN="${REFRESH_TOKEN:-}"
if [[ -z "$ACCESS_TOKEN" ]]; then
  USERNAME="cicd-test-user"
  PASSWORD=$(node -e 'process.stdout.write(require("node:crypto").randomBytes(24).toString("hex") + "Aa1!")')
  printf '%s' "$PASSWORD" | aws cognito-idp admin-set-user-password \
    --region "$REGION" --user-pool-id "$USER_POOL_ID" --username "$USERNAME" \
    --password file:///dev/stdin --permanent
  AUTH_JSON=$(printf '%s' "$PASSWORD" | jq -Rs --arg user "$USERNAME" '{USERNAME:$user, PASSWORD:.}' |
    aws cognito-idp initiate-auth --region "$REGION" --client-id "$CLIENT_ID" \
      --auth-flow USER_PASSWORD_AUTH --auth-parameters file:///dev/stdin --output json)
  unset PASSWORD
  ACCESS_TOKEN=$(jq -er '.AuthenticationResult.AccessToken' <<<"$AUTH_JSON")
  REFRESH_TOKEN=$(jq -r '.AuthenticationResult.RefreshToken // empty' <<<"$AUTH_JSON")
  unset AUTH_JSON
fi

STATE_FILE="/tmp/${STACK}-scale-state-$(date -u +%Y%m%dT%H%M%SZ).json"
if [[ -n "$RESUME_FILE" ]]; then
  STATE_FILE="$RESUME_FILE"
fi

redact_stream() {
  sed -uE \
    -e 's/\x1B\[[0-9;?]*[a-zA-Z]//g' \
    -e 's/(Bearer[ ]+|(AccessToken|RefreshToken|IdToken|Password|SecretAccessKey|SessionToken)"?[ ]*[:=][ ]*"?)[^ ",}]+/\1[REDACTED]/gi' \
    -e 's/eyJ[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+/[REDACTED]/g'
}

run_all() {
  local s1=0 s2=0 s3=0 s4=0

  echo "========================================================================"
  echo "TASK REMINDER SCHEDULING SYSTEM - CONSOLIDATED VERIFICATION REPORT"
  echo "========================================================================"
  echo "Run Timestamp (UTC) : $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "Git Branch / Commit : $BRANCH_NAME @ $COMMIT_SHA"
  echo "AWS Region / Stack  : $REGION / $STACK"
  echo "API Endpoint        : $API_ENDPOINT"
  echo "Scale Config        : count=$COUNT, spread=${SPREAD_MINUTES}m, startDelay=${START_DELAY_MINUTES}m, sla=${SLA_SECONDS}s"
  echo "Output File         : $OUTPUT_FILE"
  echo ""

  echo "------------------------------------------------------------------------"
  echo "SECTION 1: STATIC SYNTAX CHECK (node --check)"
  echo "------------------------------------------------------------------------"
  if (
    for f in src/*/*.mjs web/*.js tests/*.mjs; do
      node --check "$f"
      echo "  OK  $f"
    done
  ); then
    echo "SECTION 1 RESULT: PASS"
  else
    s1=1
    echo "SECTION 1 RESULT: FAIL"
  fi
  echo ""

  echo "------------------------------------------------------------------------"
  echo "SECTION 2: API, DST, IDEMPOTENCY & CONCURRENCY TESTS"
  echo "------------------------------------------------------------------------"
  if ACCESS_TOKEN="$ACCESS_TOKEN" node tests/test_api_concurrency.mjs "$API_ENDPOINT" "$REGION"; then
    echo "SECTION 2 RESULT: PASS"
  else
    s2=1
    echo "SECTION 2 RESULT: FAIL"
  fi
  echo ""

  echo "------------------------------------------------------------------------"
  echo "SECTION 3: OVERDUE SLA MONITOR & SNS ALERT TEST"
  echo "------------------------------------------------------------------------"
  if [[ "$SKIP_ALARM" == true ]]; then
    echo "SKIPPED (--skip-alarm)"
  else
    if PROJECT_PREFIX="$STACK" bash tests/test_alarm.sh overdue "$REGION"; then
      echo "SECTION 3 RESULT: PASS"
    else
      s3=1
      echo "SECTION 3 RESULT: FAIL"
    fi
  fi
  echo ""

  echo "------------------------------------------------------------------------"
  echo "SECTION 4: HIGH-VOLUME SCALE & DELIVERY LATENCY VERIFICATION"
  echo "------------------------------------------------------------------------"
  local scale_args=(
    "$API_ENDPOINT" "$REGION"
    --count "$COUNT"
    --spread-minutes "$SPREAD_MINUTES"
    --start-delay-minutes "$START_DELAY_MINUTES"
    --sla-seconds "$SLA_SECONDS"
    --poll-seconds "$POLL_SECONDS"
    --state-file "$STATE_FILE"
  )
  if [[ -n "$RESUME_FILE" ]]; then
    scale_args+=(--resume "$RESUME_FILE")
  fi
  if ACCESS_TOKEN="$ACCESS_TOKEN" REFRESH_TOKEN="$REFRESH_TOKEN" CLIENT_ID="$CLIENT_ID" \
      node tests/test_scale_latency.mjs "${scale_args[@]}"; then
    echo "SECTION 4 RESULT: PASS"
  else
    s4=1
    echo "SECTION 4 RESULT: FAIL"
  fi
  echo ""

  echo "========================================================================"
  echo "OVERALL VERIFICATION SUMMARY"
  echo "========================================================================"
  echo "  Section 1 (Syntax Check)                 : $([[ $s1 -eq 0 ]] && echo PASS || echo FAIL)"
  echo "  Section 2 (API / DST / Concurrency)      : $([[ $s2 -eq 0 ]] && echo PASS || echo FAIL)"
  echo "  Section 3 (Overdue SLA Monitor & Alert)  : $([[ "$SKIP_ALARM" == true ]] && echo SKIPPED || ([[ $s3 -eq 0 ]] && echo PASS || echo FAIL))"
  echo "  Section 4 (Scale >=20 & Latency Audit)   : $([[ $s4 -eq 0 ]] && echo PASS || echo FAIL)"
  echo "  Completed (UTC)                          : $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "========================================================================"

  (( s1 == 0 && s2 == 0 && s3 == 0 && s4 == 0 ))
}

set +e
run_all 2>&1 | redact_stream | tee "$OUTPUT_FILE"
EXIT_CODE=${PIPESTATUS[0]}
set -e

echo ""
echo "Saved full verification output to: $OUTPUT_FILE"
exit "$EXIT_CODE"
