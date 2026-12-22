#!/usr/bin/env bash
set -euo pipefail

target=${1:-}
region=${2:-${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}}
prefix=${PROJECT_PREFIX:-task-reminder}
export AWS_PAGER=''

case "$target" in
    create|sender) alarm="$prefix-$target-errors" ;;
    publish|sns)   alarm="$prefix-$target-failures" ;;
    *) echo "Usage: bash tests/test_alarm.sh {create|sender|publish|sns} [us-east-1|us-west-2]" >&2; exit 1 ;;
esac
[[ $# -le 2 && ($region == us-east-1 || $region == us-west-2) ]] ||
    { echo "Expected one alarm and one supported region." >&2; exit 1; }

state=$(aws cloudwatch describe-alarms --region "$region" --alarm-names "$alarm" \
    --query 'MetricAlarms[0].StateValue' --output text)
echo "$alarm ($region): $state"
[[ $state == OK ]] || { echo "Alarm must exist and be OK before testing." >&2; exit 1; }

if [[ $target == create || $target == sender ]]; then
    # Both handlers reject {} before reading or changing reminder data.
    result=$(mktemp)
    trap 'rm -f "$result"' EXIT
    error=$(aws lambda invoke --region "$region" --function-name "$prefix-$target" \
        --cli-binary-format raw-in-base64-out --payload '{}' \
        --query FunctionError --output text "$result")
    [[ $error == Unhandled ]] || { echo "Expected an unhandled Lambda error." >&2; exit 1; }
    echo "Lambda error recorded. Wait for CloudWatch to evaluate the Errors metric."
else
    # Exercise the alarm action without disrupting real SNS deliveries.
    aws cloudwatch set-alarm-state --region "$region" --alarm-name "$alarm" \
        --state-value ALARM --state-reason "Manual test of $alarm. No SNS failure was generated."
    echo "Simulated ALARM. CloudWatch will reevaluate the actual metric automatically."
fi
echo "Check CloudWatch > Alarms > $alarm > History and the $prefix-alert inbox."
