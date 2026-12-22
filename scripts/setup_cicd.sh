#!/usr/bin/env bash
set -euo pipefail

email=''
region=us-east-1
while [[ $# -gt 0 ]]; do
    case "$1" in
        --email) [[ $# -ge 2 ]] || { echo "Missing email" >&2; exit 1; }; email=$2; shift 2 ;;
        --region) [[ $# -ge 2 ]] || { echo "Missing region" >&2; exit 1; }; region=$2; shift 2 ;;
        *) echo "Usage: bash scripts/setup_cicd.sh --email ADDRESS [--region us-east-1|us-west-2]" >&2; exit 1 ;;
    esac
done
[[ $email =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]] || { echo "A valid group email is required." >&2; exit 1; }
[[ $region == us-east-1 || $region == us-west-2 ]] || { echo "Unsupported region: $region" >&2; exit 1; }

for command in git aws sam node jq tar flock curl; do
    command -v "$command" >/dev/null || { echo "Missing command: $command" >&2; exit 1; }
done

cd "$(git rev-parse --show-toplevel)"
[[ $(git branch --show-current) == main ]] || { echo "Switch to main first." >&2; exit 1; }
git_dir=$(git rev-parse --absolute-git-dir)
hook_dir=$git_dir/reminder-hooks
current=$(git config --get core.hooksPath || true)
if [[ -n $current && $current != "$hook_dir" ]] || [[ -z $current && -x $git_dir/hooks/post-merge ]]; then
    echo "Existing Git hooks detected. Setup stopped." >&2
    exit 1
fi
account=$(aws sts get-caller-identity --region "$region" --query Account --output text)
[[ $account =~ ^[0-9]{12}$ ]] || { echo "Unable to determine AWS account." >&2; exit 1; }

umask 077
mkdir -p "$hook_dir"
: > "$hook_dir/success"
install -m 755 .githooks/post-merge scripts/deploy.sh "$hook_dir/"
printf '%s\n' "$email" > "$hook_dir/email"
printf '%s\n' "$region" > "$hook_dir/region"
printf '%s\n' "$account" > "$hook_dir/account"
git config --local pull.ff only
git config --local pull.rebase false
git config --local core.hooksPath "$hook_dir"
echo "Git hook installed. Starting initial deployment."
"$hook_dir/deploy.sh"
