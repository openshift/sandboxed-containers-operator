#!/bin/bash
# Discover Mintmaker, Nudge or Test-FBC PRs and fetch their status in one pass.
# Combines list-prs.sh + get-pr-status.sh into a single snapshot.
#
# Usage: ./snapshot-prs.sh --mintmaker|--nudge|--test-fbc [--repo REPO_NAME] [--product PRODUCT_NAME]
#
# Output: JSON array of PR status objects:
#   [{repo, pr, title, head_sha, components, build_checks_passed,
#     build_checks_failed, pending_checks, has_ok_to_test, has_lgtm,
#     has_mintmaker_skip}, ...]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

PR_TYPE=""
REPO_FILTER=""
PRODUCT_FILTER=""

while [[ $# -gt 0 ]]; do
    case $1 in
        --mintmaker|--nudge|--test-fbc)
            PR_TYPE="$1"
            shift
            ;;
        --repo)
            REPO_FILTER="--repo $2"
            shift 2
            ;;
        --product)
            PRODUCT_FILTER="--product $2"
            shift 2
            ;;
        *)
            echo "Usage: $0 --mintmaker|--nudge|--test-fbc [--repo REPO_NAME] [--product PRODUCT_NAME]" >&2
            exit 1
            ;;
    esac
done

if [[ -z "$PR_TYPE" ]]; then
    echo "Usage: $0 --mintmaker|--nudge|--test-fbc [--repo REPO_NAME] [--product PRODUCT_NAME]" >&2
    exit 1
fi

prs=$("$SCRIPT_DIR/list-prs.sh" "$PR_TYPE" $REPO_FILTER $PRODUCT_FILTER)

snapshot='[]'
status_err=$(mktemp)
trap 'rm -f "$status_err"' EXIT
while IFS= read -r pr; do
    repo=$(echo "$pr" | jq -r '.repo')
    number=$(echo "$pr" | jq -r '.number')
    # Capture stderr separately: gh (or the tools it wraps) may print hints
    # and warnings there, and they must not get mixed into the JSON output.
    if ! status=$("$SCRIPT_DIR/get-pr-status.sh" --repo "$repo" --pr "$number" 2>"$status_err"); then
        echo "Warning: failed to get status for $repo #$number: $(cat "$status_err")" >&2
        continue
    fi
    entry=$(echo "$status" | jq --arg repo "$repo" \
        '{repo: $repo, pr: .number, title: .title,
          base_branch: (.base_branch // ""),
          head_sha: (.head_sha // ""),
          components: (.components // []),
          build_checks_passed,
          build_checks_failed: (.build_checks_failed // []),
          other_checks_failed: (.other_checks_failed // []),
          pending_checks,
          has_ok_to_test,
          has_lgtm,
          has_mintmaker_skip: ((.labels // []) | any(. == "mintmaker-skip")),
          has_hold: ((.labels // []) | any(. == "do-not-merge/hold"))}')
    snapshot=$(echo "$snapshot" | jq --argjson e "$entry" '. + [$e]')
done < <(echo "$prs" | jq -c '.[]')

echo "$snapshot" | jq '.'
