#!/usr/bin/env bash
set -euo pipefail

target=${1:-}
region=${2:-${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}}
prefix=${PROJECT_PREFIX:-task-reminder}
export AWS_PAGER=''

case "$target" in
    create|sender|sla-monitor) alarm="$prefix-$target-errors" ;;
    publish|sns)               alarm="$prefix-$target-failures" ;;
    overdue)                   alarm="$prefix-overdue-reminders" ;;
    *) echo "Usage: bash tests/test_alarm.sh {create|sender|sla-monitor|publish|sns|overdue} [us-east-1|us-west-2]" >&2; exit 1 ;;
esac
[[ $# -le 2 && ($region == us-east-1 || $region == us-west-2) ]] ||
    { echo "Expected one alarm and one supported region." >&2; exit 1; }

state=$(aws cloudwatch describe-alarms --region "$region" --alarm-names "$alarm" \
    --query 'MetricAlarms[0].StateValue' --output text)
echo "$alarm ($region): $state"
[[ $state == OK ]] || { echo "Alarm must exist and be OK before testing." >&2; exit 1; }

if [[ $target == create || $target == sender || $target == sla-monitor ]]; then
    # Reject invalid/simulated payload before touching real reminder data.
    result=$(mktemp)
    trap 'rm -f "$result"' EXIT
    payload='{}'
    if [[ $target == sla-monitor ]]; then
        payload='{"simulateError":true}'
    fi
    error=$(aws lambda invoke --region "$region" --function-name "$prefix-$target" \
        --cli-binary-format raw-in-base64-out --payload "$payload" \
        --query FunctionError --output text "$result")
    [[ $error == Unhandled ]] || { echo "Expected an unhandled Lambda error." >&2; exit 1; }
    echo "Lambda error recorded. Wait for CloudWatch to evaluate the Errors metric."
elif [[ $target == overdue ]]; then
    # Insert a temporary synthetic overdue reminder (10m past due), invoke SLAMonitor, then clean it up.
    table="$prefix-db"
    test_id=$(node -e 'console.log(require("node:crypto").randomUUID())')
    due_utc=$(node -e 'console.log(new Date(Date.now() - 10 * 60_000).toISOString())')
    now_utc=$(node -e 'console.log(new Date().toISOString())')
    result=$(mktemp)
    cleanup() {
        rm -f "$result"
        aws dynamodb delete-item --region "$region" --table-name "$table" \
            --key "{\"reminderId\":{\"S\":\"$test_id\"}}" >/dev/null 2>&1 || true
    }
    trap cleanup EXIT

    echo "Inserting temporary overdue reminder $test_id (scheduledAtUtc=$due_utc)..."
    aws dynamodb put-item --region "$region" --table-name "$table" --item "$(jq -cn \
        --arg id "$test_id" --arg due "$due_utc" --arg now "$now_utc" '{
            reminderId: {S: $id},
            userId: {S: "sla-monitor-test"},
            subject: {S: "[SLA Test] Overdue Reminder (>5m)"},
            message: {S: "Synthetic overdue record created by tests/test_alarm.sh overdue"},
            scheduledAtUtc: {S: $due},
            timezone: {S: "UTC"},
            status: {S: "SCHEDULED"},
            createdAt: {S: $now}
        }')"

    echo "Invoking $prefix-sla-monitor..."
    aws lambda invoke --region "$region" --function-name "$prefix-sla-monitor" \
        --cli-binary-format raw-in-base64-out --payload '{}' "$result" >/dev/null
    cat "$result"
    echo ""
    jq -e '.overdueCount >= 1 and .newlyAlertedCount >= 1 and (.snsMessageId | type == "string")' "$result" >/dev/null \
        || { echo "SLAMonitor did not detect/alert the overdue reminder." >&2; exit 1; }

    echo "Cleaning up temporary overdue reminder $test_id..."
    aws dynamodb delete-item --region "$region" --table-name "$table" \
        --key "{\"reminderId\":{\"S\":\"$test_id\"}}"
    echo "Overdue detection + SNS alert succeeded. Wait ~1-5m for $alarm to enter ALARM, then auto-recover to OK."
else
    # Exercise the alarm action without disrupting real SNS deliveries.
    aws cloudwatch set-alarm-state --region "$region" --alarm-name "$alarm" \
        --state-value ALARM --state-reason "Manual test of $alarm. No SNS failure was generated."
    echo "Simulated ALARM. CloudWatch will reevaluate the actual metric automatically."
fi
echo "Check CloudWatch > Alarms > $alarm > History and the $prefix-alert inbox."
