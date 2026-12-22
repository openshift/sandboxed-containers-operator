#!/bin/bash
# Test-FBC PR processing workflow.
# Handles the nudge PRs that update a product's test catalog: they carry the
# konflux-nudge label and their title updates the product's operator bundle
# image (see PRODUCT_TEST_FBC_BUNDLE in repos.sh, e.g. "chore(deps): update
# osc-operator-bundle ..."). They are deliberately excluded from the regular
# nudge flow and should only run when the Mintmaker and Nudge queues of the
# product are fully drained.
#
# Usage: ./process-test-fbc.sh [--dry-run] [--product PRODUCT_NAME]
#
# With --dry-run: analyzes what would be done without performing labels or merges
# With --product: only processes the test-fbc PRs of that product's repositories
#
# Output: JSON
#   {
#     "empty":    true|false,
#     "labelled": [...],
#     "merged":   [...],
#     "skipped":  [...]
#   }

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/repos.sh"

# Parse options
DRY_RUN=false
PRODUCT=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    --product)
      PRODUCT="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [[ -n "$PRODUCT" ]]; then
    if [[ -z "${PRODUCT_TEST_FBC_BUNDLE[$PRODUCT]:-}" ]]; then
        echo "Error: Unknown product '$PRODUCT'" >&2
        echo "Valid products: ${!PRODUCT_TEST_FBC_BUNDLE[*]}" >&2
        exit 1
    fi
fi

snapshot=$("$SCRIPT_DIR/snapshot-prs.sh" --test-fbc ${PRODUCT:+--product "$PRODUCT"})

if [ "$(echo "$snapshot" | jq 'length')" -eq 0 ]; then
    echo '{"empty":true,"labelled":[],"merged":[],"skipped":[],"held":[]}'
    exit 0
fi

labelled='[]'
merged='[]'
skipped='[]'
held='[]'

# Process each PR sorted by number (oldest first)
while IFS= read -r pr; do
    repo=$(echo "$pr"    | jq -r '.repo')
    num=$(echo "$pr"     | jq -r '.pr')
    branch=$(echo "$pr"  | jq -r '.base_branch')

    if [ "$(echo "$pr" | jq -r '.has_hold')" = "true" ]; then
        held=$(echo "$held" | jq --argjson p "$pr" '. + [$p]')
        continue
    fi
    has_ok=$(echo "$pr"  | jq -r '.has_ok_to_test')
    has_lgtm=$(echo "$pr" | jq -r '.has_lgtm')
    build_ok=$(echo "$pr" | jq -r '.build_checks_passed')
    pending=$(echo "$pr"  | jq -r '.pending_checks')
    other_n=$(echo "$pr"  | jq -r '.other_checks_failed | length')
    comps_str=$(echo "$pr" | jq -r '.components | join(" ")')
    gh_repo=$(repo_to_github "$repo")

    safety=$("$SCRIPT_DIR/check-merge-safety.sh" \
        --components "$comps_str" \
        --repo "$gh_repo" --branch "$branch" \
        2>/dev/null) || \
        safety='{"safe_to_merge":false,"blocking":[{"reason":"safety check failed"}]}'
    safe=$(echo "$safety" | jq -r '.safe_to_merge')

    if [ "$safe" != "true" ]; then
        blocking=$(echo "$safety" | jq '.blocking')
        block_reason=$(echo "$blocking" | jq -r '[.[].reason] | join("; ")')
        skipped=$(echo "$skipped" | jq --argjson p "$pr" --argjson b "$blocking" --arg r "$block_reason" \
            '. + [$p + {"_skip_reason":$r,"_blocking":$b}]')
        continue
    fi

    if [ "$has_ok" = "false" ]; then
        if [ "$build_ok" != "true" ] || [ "$other_n" -gt 0 ]; then
            if [ "$build_ok" != "true" ]; then
                failed=$(echo "$pr" | jq -r '.build_checks_failed | join(", ")')
                reason="build checks failed: ${failed}"
            else
                other_names=$(echo "$pr" | jq -r '.other_checks_failed | join(", ")')
                reason="developer verification needed — other checks failed: ${other_names}"
            fi
            skipped=$(echo "$skipped" | jq --argjson p "$pr" --arg r "$reason" \
                '. + [$p + {"_skip_reason":$r}]')
            continue
        fi
        label_success=false
        if [ "$DRY_RUN" = true ]; then
            label_success=true
        elif "$SCRIPT_DIR/label-pr.sh" --repo "$repo" --pr "$num" \
                --label ok-to-test >/dev/null 2>&1; then
            label_success=true
        fi
        if [ "$label_success" = true ]; then
            labelled=$(echo "$labelled" | jq --argjson p "$pr" \
                '. + [$p + {"_label":"ok-to-test"}]')
        else
            skipped=$(echo "$skipped" | jq --argjson p "$pr" \
                '. + [$p + {"_skip_reason":"failed to apply ok-to-test label"}]')
        fi
        continue
    fi

    if [ "$pending" -gt 0 ] || [ "$build_ok" != "true" ] || [ "$other_n" -gt 0 ]; then
        if [ "$pending" -gt 0 ]; then
            reason="${pending} check(s) still pending"
        elif [ "$build_ok" != "true" ]; then
            failed=$(echo "$pr" | jq -r '.build_checks_failed | join(", ")')
            reason="build checks failed: ${failed}"
        else
            other_names=$(echo "$pr" | jq -r '.other_checks_failed | join(", ")')
            reason="developer verification needed — other checks failed: ${other_names}"
        fi
        skipped=$(echo "$skipped" | jq --argjson p "$pr" --arg r "$reason" \
            '. + [$p + {"_skip_reason":$r}]')
        continue
    fi

    if [ "$has_lgtm" = "false" ]; then
        label_success=false
        if [ "$DRY_RUN" = true ]; then
            label_success=true
        elif "$SCRIPT_DIR/label-pr.sh" --repo "$repo" --pr "$num" \
                --label lgtm >/dev/null 2>&1; then
            label_success=true
        fi
        if [ "$label_success" = true ]; then
            labelled=$(echo "$labelled" | jq --argjson p "$pr" \
                '. + [$p + {"_label":"lgtm"}]')
        else
            skipped=$(echo "$skipped" | jq --argjson p "$pr" \
                '. + [$p + {"_skip_reason":"failed to apply lgtm label"}]')
        fi
        continue
    fi

    if [ "$DRY_RUN" = false ]; then
        head_sha=$(echo "$pr" | jq -r '.head_sha // ""')
        result=$("$SCRIPT_DIR/merge-pr.sh" --repo "$repo" --pr "$num" \
            ${head_sha:+--head-sha "$head_sha"} 2>/dev/null) || true
        if ! echo "$result" | jq -e '.success' >/dev/null 2>&1; then
            result='{"success":false,"message":"merge command failed"}'
        fi
        if [ "$(echo "$result" | jq -r '.success')" = "true" ]; then
            merged=$(echo "$merged" | jq --argjson p "$pr" '. + [$p]')
        else
            msg=$(echo "$result" | jq -r '.message // "unknown error"')
            skipped=$(echo "$skipped" | jq --argjson p "$pr" --arg m "$msg" \
                '. + [$p + {"_skip_reason":"merge failed: \($m)"}]')
        fi
    else
        # In dry-run, assume merge would succeed
        merged=$(echo "$merged" | jq --argjson p "$pr" '. + [$p]')
    fi
done < <(echo "$snapshot" | jq -c 'sort_by(.pr) | .[]')

jq -n \
    --argjson labelled "$labelled" \
    --argjson merged   "$merged"   \
    --argjson skipped  "$skipped"  \
    --argjson held     "$held"     \
    '{"empty":false,"labelled":$labelled,"merged":$merged,"skipped":$skipped,"held":$held}'
