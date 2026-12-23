#!/bin/bash
# Call this (possibly with 'watch') to keep an eye on PRs that the scripts will process
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/repos.sh"

# Build a repo short-name -> product map for jq
repo_product_json=$(
    for key in "${!REPO_PRODUCT[@]}"; do
        jq -n --arg k "$key" --arg v "${REPO_PRODUCT[$key]}" '{($k): $v}'
    done | jq -s 'add'
)

jq -rs 'add' \
    <("$SCRIPT_DIR/snapshot-prs.sh" --mintmaker | jq '[.[] | .+{type:"mintmaker"}]') \
    <("$SCRIPT_DIR/snapshot-prs.sh" --nudge     | jq '[.[] | .+{type:"nudge"}]') \
    <("$SCRIPT_DIR/snapshot-prs.sh" --test-fbc  | jq '[.[] | .+{type:"test-fbc"}]') |   { printf 'PRODUCT\tREPO\tPR #\tTYPE\tBRANCH\tOK2TEST\tLGTM\tHOLD\tCHECKS\tTITLE\n'; jq -r --argjson rp "$repo_product_json" '.[] | [
    ($rp[.repo] // "-"),
    .repo,
    (.pr | tostring),
    .type,
    .base_branch,
    (if .has_ok_to_test then "X" else "-" end),
    (if .has_lgtm then "X" else "-" end),
    (if .has_hold then "X" else "-" end),
    (if (.pending_checks > 0) then "pending(\(.pending_checks))"
     elif (.other_checks_failed | length) > 0 then "other_fail(\(.other_checks_failed | length))"
     elif .build_checks_passed then "pass"
     else "FAIL" end),
    .title
  ] | @tsv'; } |   column -t -s $'\t'
