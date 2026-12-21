#!/usr/bin/env bash
set -euo pipefail

branch=main
stack=task-reminder
cd "$(git rev-parse --show-toplevel)"
dir=$(git rev-parse --absolute-git-dir)/reminder-hooks
[[ -s $dir/email ]] || { echo "Run scripts/setup_cicd.sh first."; exit 1; }
exec 9>"$dir/lock"
flock -n 9 || { echo "Deployment already running."; exit 1; }

sha=$(git rev-parse HEAD)
if [[ $(git branch --show-current) != "$branch" || $sha != "$(git rev-parse "origin/$branch")" ]]; then
    echo "Deploy only the synced $branch branch."
    exit 1
fi
email=$(<"$dir/email")
account=$(<"$dir/account")
region=$(<"$dir/region")
export AWS_REGION="$region" AWS_DEFAULT_REGION="$region" AWS_PAGER='' SAM_CLI_TELEMETRY=0
[[ $(aws sts get-caller-identity --query Account --output text) == "$account" ]] ||
    { echo "AWS account changed. Run setup again."; exit 1; }
if [[ -f $dir/success && $(<"$dir/success") == "$sha" ]]; then
    echo "Already deployed $sha"
    exit 0
fi

tmp=$(mktemp -d)
stream="deploy-$(git rev-parse --short HEAD)-$(date -u +%Y%m%dT%H%M%SZ)"
group="/$stack/cicd"
exec 3>&1
exec > >(tee -a "$dir/deploy.log" "$tmp/run.log") 2>&1
logger_pid=$!

finish() {
    result=$?
    set +e
    if (( result != 0 )); then echo "CI/CD FAILED: $stage"; fi
    exec >&3 2>&1
    wait "$logger_pid"
    # Keep the full log locally. Upload only pipeline messages to CloudWatch.
    jq -Rsc --argjson now "$(date +%s%3N)" '
        split("\n") | map(select(startswith("CI/CD ")) | {timestamp:$now,message:.})
    ' "$tmp/run.log" > "$tmp/events.json"
    aws logs create-log-stream --log-group-name "$group" --log-stream-name "$stream" &&
        aws logs put-log-events --log-group-name "$group" --log-stream-name "$stream" \
            --log-events "file://$tmp/events.json" >/dev/null ||
        echo "CloudWatch unavailable. See $dir/deploy.log"
    rm -rf "$tmp"
    exit "$result"
}
stage="source validation"
trap finish EXIT
echo "CI/CD $branch $sha $region"
git archive "$sha" template.yaml src web tests | tar -x -C "$tmp"
cd "$tmp"
for file in src/*/*.mjs web/*.js tests/*.mjs; do node --check "$file"; done
echo "CI/CD source validation passed"
stage="sam validate"
sam validate --lint
echo "CI/CD template validation passed"
stage="sam build"
sam build
echo "CI/CD build passed"

stage="CloudFormation deployment"
sam deploy --template-file .aws-sam/build/template.yaml --stack-name "$stack" \
    --resolve-s3 --s3-prefix "$stack" --no-confirm-changeset --no-fail-on-empty-changeset \
    --tags Project=TaskReminder Deployment="$stack" \
    --parameter-overrides "ProjectPrefix=$stack" "NotificationEmail=$email" \
        "LabRoleArn=arn:aws:iam::$account:role/LabRole"
echo "CI/CD stack deployed"
outputs=$(aws cloudformation describe-stacks --stack-name "$stack" --query 'Stacks[0].Outputs' --output json)
output() { jq -er --arg key "$1" '.[] | select(.OutputKey == $key) | .OutputValue' <<< "$outputs"; }
api=$(output ApiEndpoint)
bucket=$(output WebsiteBucket)
topic=$(output TopicArn)
group=$(output PipelineLogGroupName)

stage="website upload"
tz=America/New_York
if [[ $region == us-west-2 ]]; then tz=America/Los_Angeles; fi
jq -nr --arg api "$api" --arg region "$region" --arg tz "$tz" \
    '"window.APP_CONFIG = " + ({apiBaseUrl:$api, region:$region, dstTimezone:$tz}|tojson) + ";"' > web/config.js
aws s3 sync web/ "s3://$bucket/" --exclude '.gitkeep' --only-show-errors
website=$(output WebsiteUrl)
echo "CI/CD website deployed $website"
echo "CI/CD API $api"

stage="SNS verification"
subscriptions=$(aws sns list-subscriptions-by-topic --topic-arn "$topic" --output json)
if ! jq -e --arg email "$email" '
    .Subscriptions | length == 1 and .[0].Protocol == "email" and
    .[0].Endpoint == $email and (.[0].SubscriptionArn | startswith("arn:"))
' <<< "$subscriptions" >/dev/null; then
    echo "CI/CD tests paused. Confirm the group email as the only SNS subscription, then run bash scripts/deploy.sh"
    exit 0
fi

stage="integration tests"
node tests/test_api_concurrency.mjs "$api" "$region"
echo "$sha" > "$dir/success"
echo "CI/CD SUCCESS: integration tests passed"
