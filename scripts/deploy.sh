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
email=${email,,}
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

# A summary closes the step. Keep its title on the first line in CloudWatch.
log_event() {
    # 250k Unicode characters leave room for the title even at four bytes each.
    printf '%s' "$2" | jq -Rsc --arg title "$1" --argjson time "$(date +%s%3N)" '
        rtrimstr("\n") as $body |
        range(0; ([($body | length), 1] | max); 250000) as $offset |
        {timestamp: $time, message: ($title +
            (if $offset > 0 then " (continued)" else "" end) +
            (if $body == "" then "" else "\n" + $body[$offset:$offset+250000] end))}
    '
}

collect_logs() {
    local line details=''
    while IFS= read -r line || [[ -n $line ]]; do
        printf '%s\n' "$line" >&3
        if [[ $line == "CI/CD "* ]]; then
            log_event "$line" "$details" || return 1
            details=''
        else
            details+="$line"$'\n'
        fi
    done
    if [[ -n $details ]]; then log_event "CI/CD remaining output" "$details"; fi
}

upload_logs() {
    local batch response
    local destination=(--log-group-name "$group" --log-stream-name "$stream")
    aws logs create-log-stream "${destination[@]}" || return 1
    while IFS= read -r batch; do
        response=$(printf '%s\n' "$batch" | aws logs put-log-events "${destination[@]}" \
            --log-events file:///dev/stdin --output json) || return 1
        jq -e '.rejectedLogEventsInfo == null' <<< "$response" >/dev/null || return 1
    done
}

# Buffer events until SAM has created the log group. No persistent log file.
pipeline_logs() {
    local batches
    batches=$(sed -uE \
        -e 's/\x1B\[[0-9;?]*[a-zA-Z]//g' \
        -e 's/(Bearer[ ]+|(AccessToken|RefreshToken|IdToken|Password|SecretAccessKey|SessionToken)"?[ ]*[:=][ ]*"?)[^ ",}]+/\1[REDACTED]/gi' \
        -e 's/eyJ[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+|[a-f0-9]{48}Aa1!/[REDACTED]/g' |
        collect_logs | jq -sc '
            if length <= 10000 and (map((.message | utf8bytelength) + 26) | add) <= 1048576
            then . else .[] | [.] end
        ') || return 1
    upload_logs <<< "$batches" || return 1
    echo "CloudWatch Logs: $group / $stream" >&3
}

exec 3>&1
exec > >(pipeline_logs) 2>&1
logger_pid=$!

finish() {
    result=$?
    set +e
    if (( result != 0 )); then echo "CI/CD FAILED: $stage"; fi
    exec >&3 2>&1
    wait "$logger_pid" || echo "CloudWatch upload incomplete. See terminal output." >&2
    rm -rf "$tmp"
    exit "$result"
}
stage="source validation"
trap finish EXIT
echo "CI/CD $branch $sha $region"
git archive "$sha" template.yaml src web tests | tar -x -C "$tmp"
cd "$tmp"
for file in src/*/*.mjs web/*.js tests/*.mjs; do
    echo "Checking $file"
    node --check "$file"
done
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
    --parameter-overrides "ProjectPrefix=$stack" "AlertEmail=$email" \
        "LabRoleArn=arn:aws:iam::$account:role/LabRole"
echo "CI/CD stack deployed"
echo "Confirm the $stack-alert SNS subscription in the group inbox on first deployment."
outputs=$(aws cloudformation describe-stacks --stack-name "$stack" --query 'Stacks[0].Outputs' --output json)
output() { jq -er --arg key "$1" '.[] | select(.OutputKey == $key) | .OutputValue' <<< "$outputs"; }
api=$(output ApiEndpoint)
bucket=$(output WebsiteBucket)
website=$(output WebsiteUrl)
client=$(output ClientId)
pool=$(output UserPoolId)
domain=$(output CognitoDomain)
whitelist=$(output WhitelistTableName)

stage="whitelist initialization"
# Keep the marker even when the administrator removes the initial address.
seed=$(aws dynamodb get-item --table-name "$whitelist" --consistent-read \
    --key '{"email":{"S":"#seed"}}' --query Item.email.S --output text)
if [[ $seed == None ]]; then
    jq -n --arg table "$whitelist" --arg email "$email" '
        ["#seed", $email] | map({Put: {
            TableName: $table, ConditionExpression: "attribute_not_exists(email)",
            Item: {email: {S: .}, enabled: {BOOL: (. == $email)}}
        }})' > seed.json
    aws dynamodb transact-write-items --transact-items file://seed.json
    echo "Initialized $whitelist with the group email"
    echo "CI/CD whitelist initialized"
fi

stage="website upload"
tz=America/New_York
if [[ $region == us-west-2 ]]; then tz=America/Los_Angeles; fi
jq -nr --arg api "$api" --arg region "$region" --arg tz "$tz" \
    --arg clientId "$client" --arg userPoolId "$pool" --arg websiteUrl "$website" --arg cognitoDomain "$domain" \
    '"window.APP_CONFIG = " + ({apiBaseUrl:$api, region:$region, dstTimezone:$tz,
      clientId:$clientId, userPoolId:$userPoolId, websiteUrl:$websiteUrl, cognitoDomain:$cognitoDomain}|tojson) + ";"' > web/config.js
aws s3 sync web/ "s3://$bucket/" --exclude '.gitkeep' --no-progress
echo "CI/CD website deployed $website"
echo "CI/CD API $api"

stage="Cognito test account"
username=cicd-test-user
user_args=(--user-pool-id "$pool" --username "$username")
if profile=$(aws cognito-idp admin-get-user "${user_args[@]}" --output json 2>user.err); then
    if ! jq -e --arg email "$email" '
        .Enabled and any(.UserAttributes[]; .Name == "email" and .Value == $email)
        and any(.UserAttributes[]; .Name == "email_verified" and .Value == "true")
    ' <<< "$profile" >/dev/null; then
        echo "Test account disabled or verified email does not match. Password unchanged."
        exit 1
    fi
elif grep -q 'UserNotFoundException' user.err; then
    aws cognito-idp admin-create-user "${user_args[@]}" --message-action SUPPRESS \
        --user-attributes "Name=email,Value=$email" Name=email_verified,Value=true >/dev/null
    echo "Created Cognito test account"
else
    cat user.err >&2
    exit 1
fi

stage="Cognito authentication"
echo "Authenticating $username with USER_PASSWORD_AUTH"
# Pass secrets through stdin, outside command arguments and deployment logs.
password=$(node -e 'process.stdout.write(require("node:crypto").randomBytes(24).toString("hex") + "Aa1!")')
printf '%s' "$password" | aws cognito-idp admin-set-user-password "${user_args[@]}" \
    --password file:///dev/stdin --permanent
token=$(printf '%s' "$password" | jq -Rs --arg user "$username" '{USERNAME:$user, PASSWORD:.}' |
    aws cognito-idp initiate-auth --client-id "$client" --auth-flow USER_PASSWORD_AUTH \
        --auth-parameters file:///dev/stdin --output json |
    jq -er '.AuthenticationResult.AccessToken | select(type == "string" and length > 0)')
unset password
echo "CI/CD Cognito login passed"

stage="SNS verification"
subscription_status() {
    printf 'Authorization: Bearer %s\n' "$token" |
        curl -fsS --max-time 30 -H @- -X "$1" "$api/subscription" | jq -er '.status'
}
deadline=$((SECONDS + 300))
status=$(subscription_status GET)
echo "SNS subscription status: $status"
if [[ $status == NOT_SUBSCRIBED ]]; then
    status=$(subscription_status POST)
fi
while true; do
    if [[ $status == SUBSCRIBED ]]; then
        echo "CI/CD SNS subscription confirmed"
        break
    fi
    remaining=$((deadline - SECONDS))
    if (( remaining <= 0 )); then
        echo "CI/CD PAUSED: confirm the group email, then run bash scripts/deploy.sh"
        exit 0
    fi
    echo "Waiting for SNS confirmation ($remaining seconds remaining)"
    sleep "$((remaining < 10 ? remaining : 10))"
    status=$(subscription_status GET)
done

stage="integration tests"
ACCESS_TOKEN="$token" node tests/test_api_concurrency.mjs "$api" "$region"
unset token
echo "$sha" > "$dir/success"
echo "CI/CD SUCCESS: integration tests passed"
