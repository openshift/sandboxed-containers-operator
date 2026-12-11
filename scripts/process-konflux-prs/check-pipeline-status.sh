#!/bin/bash
# Check the status of Konflux pipelines for a component
# Usage: ./check-pipeline-status.sh --component COMPONENT_NAME [--type on-pull-request|on-push]
#           [--pr-id PR_ID --repo REPO_NAME] [--namespace NAMESPACE]
#
# Outputs JSON with pipeline status
#
# For --type on-pull-request, --pr-id and --repo are required: on-pull-request
# pipelinerun names do NOT embed the PR id (they look like
# "<component>-on-pull-request-<random>"), so the run is identified through the
# GitHub check run's detailsUrl instead (get-pipelinerun-logs.sh). The run is
# then described from the live cluster, falling back to KubeArchive once it has
# been pruned.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/repos.sh"

COMPONENT=""
PIPELINE_TYPE="on-push"
PR_ID=""
REPO_NAME=""
NAMESPACE="ose-osc-tenant"

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --component)
            COMPONENT="$2"
            shift 2
            ;;
        --type)
            PIPELINE_TYPE="$2"
            shift 2
            ;;
        --pr-id)
            PR_ID="$2"
            shift 2
            ;;
        --repo)
            REPO_NAME="$2"
            shift 2
            ;;
        --namespace)
            NAMESPACE="$2"
            shift 2
            ;;
        *)
            echo "Usage: $0 --component COMPONENT_NAME [--type on-pull-request|on-push] [--pr-id PR_ID --repo REPO_NAME] [--namespace NAMESPACE]" >&2
            exit 1
            ;;
    esac
done

if [[ -z "$COMPONENT" ]]; then
    echo "Usage: $0 --component COMPONENT_NAME [--type on-pull-request|on-push] [--pr-id PR_ID --repo REPO_NAME] [--namespace NAMESPACE]" >&2
    exit 1
fi

# on-pull-request runs are resolved through the GitHub check run (see header)
if [[ "$PIPELINE_TYPE" == "on-pull-request" ]]; then
    if [[ -z "$PR_ID" || -z "$REPO_NAME" ]]; then
        echo "Error: --pr-id and --repo are required when --type is on-pull-request" >&2
        echo "Usage: $0 --component COMPONENT_NAME --type on-pull-request --pr-id PR_ID --repo REPO_NAME [--namespace NAMESPACE]" >&2
        exit 1
    fi
    if [[ -z "${REPOS[$REPO_NAME]:-}" ]]; then
        echo "Error: Unknown repository '$REPO_NAME'" >&2
        echo "Valid repositories: ${!REPOS[*]}" >&2
        exit 1
    fi

    # Resolve the run through the GitHub check run (see header). The check run
    # carries the pipelinerun name in its detailsUrl, which stays valid after
    # the run has been pruned from the cluster.
    if ! pr_json=$("$SCRIPT_DIR/get-pipelinerun-logs.sh" describe \
            --repo "$REPO_NAME" --pr "$PR_ID" --component "$COMPONENT" \
            --namespace "$NAMESPACE"); then
        echo "Error: failed to resolve the on-pull-request pipelinerun for component $COMPONENT (PR $PR_ID)" >&2
        exit 1
    fi

    latest_run=$(echo "$pr_json" | jq '{
        name: .metadata.name,
        status: (.status.conditions[0].status // "Unknown"),
        reason: (.status.conditions[0].reason // "Unknown"),
        startTime: .status.startTime,
        completionTime: .status.completionTime
    }')
    matching_runs=$(echo "$latest_run" | jq -s '.')
else
    # List pipeline runs (on-push)
    pipelineruns=$(tkn pipelinerun list \
        --namespace "$NAMESPACE" \
        --output json 2>/dev/null || echo '{"items":[]}')

    # Filter for matching pipeline runs
    PATTERN="${COMPONENT}-${PIPELINE_TYPE}"
    matching_runs=$(echo "$pipelineruns" | jq --arg pattern "$PATTERN" '
        [(.items // [])[] |
         select(.metadata.generateName != null) |
         select(.metadata.generateName | type == "string") |
         select(.metadata.generateName | startswith($pattern)) |
         {
            name: .metadata.name,
            status: (.status.conditions[0].status // "Unknown"),
            reason: (.status.conditions[0].reason // "Unknown"),
            startTime: .status.startTime,
            completionTime: .status.completionTime
         }] |
        sort_by(.startTime) |
        reverse
    ')

    # Get most recent run
    latest_run=$(echo "$matching_runs" | jq '.[0] // null')
fi

result=$(jq -n \
    --arg component "$COMPONENT" \
    --arg type "$PIPELINE_TYPE" \
    --argjson latest "$latest_run" \
    --argjson all "$matching_runs" \
    '{
        component: $component,
        pipeline_type: $type,
        latest: $latest,
        all_runs: $all
    }')

echo "$result" | jq '.'
