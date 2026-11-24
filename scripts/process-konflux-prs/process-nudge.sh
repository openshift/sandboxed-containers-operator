#!/bin/bash
# Full Nudge PR processing workflow: Mintmaker-block filter, hold-back grouping,
# labelling, and merging.
# Replaces the manual Phase A / Phase B / Phase C loop that Claude used to run.
#
# Usage: ./process-nudge.sh [--dry-run]
#
# With --dry-run: analyzes what would be done without performing labels or merges
#
# Output: JSON
#   {
#     "labelled":  [...],  -- PRs that received a new label (_label field)
#     "merged":    [...],  -- PRs successfully merged this run
#     "held_back": [...],  -- PRs intentionally held (lowest-numbered in group) (_held_reason)
#     "skipped":   [...]   -- PRs blocked for any reason (_skip_reason, optional _blocking)
#   }

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Parse options
DRY_RUN=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

repo_to_github() {
    case "$1" in
        osc)               echo "openshift/sandboxed-containers-operator" ;;
        cloud-api-adaptor) echo "openshift/cloud-api-adaptor" ;;
        compute-artifacts) echo "openshift/confidential-compute-artifacts" ;;
        kata-containers)   echo "openshift/kata-containers" ;;
        podvm-scripts)     echo "confidential-devhub/coco-podvm-scripts" ;;
        osc-console-plugin)     echo "openshift/osc-console-plugin" ;;
        coco-console-plugin)   echo "openshift/coco-console-plugin" ;;
        *)                 echo "" ;;
    esac
}

empty_result='{"labelled":[],"merged":[],"held_back":[],"skipped":[],"held":[]}'

# ─── phase a: mintmaker-blocked component set ─────────────────────────────────

mm_snapshot=$("$SCRIPT_DIR/snapshot-prs.sh" --mintmaker)
# Union of components that open Mintmaker PRs will rebuild.
# Hold PRs are excluded: they are not being processed and should not block nudge PRs.
mintmaker_components=$(echo "$mm_snapshot" | jq -r '[.[] | select(.has_hold == false) | .components[]] | unique | .[]')

# ─── nudge snapshot ───────────────────────────────────────────────────────────

nudge_snapshot=$("$SCRIPT_DIR/snapshot-prs.sh" --nudge)

if [ "$(echo "$nudge_snapshot" | jq 'length')" -eq 0 ]; then
    echo "$empty_result"
    exit 0
fi

# Component names sorted by length descending to prefer more specific matches
# (e.g. "osc-caa-webhook" before "osc-caa") when searching PR titles.
all_components=$("$SCRIPT_DIR/get-component-info.sh" | \
    jq -r '[.[].name] | sort_by(-length) | .[]')

tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT

labelled='[]'
merged='[]'
held_back='[]'
skipped='[]'
held='[]'
working='[]'

# ─── filter hold PRs ─────────────────────────────────────────────────────────

while IFS= read -r pr; do
    if [ "$(echo "$pr" | jq -r '.has_hold')" = "true" ]; then
        held=$(echo "$held" | jq --argjson p "$pr" '. + [$p]')
    else
        working=$(echo "$working" | jq --argjson p "$pr" '. + [$p]')
    fi
done < <(echo "$nudge_snapshot" | jq -c '.[]')

if [ "$(echo "$working" | jq 'length')" -eq 0 ]; then
    echo "$empty_result" | jq --argjson h "$held" '. + {"held":$h}'
    exit 0
fi

# Re-assign nudge_snapshot to only non-hold PRs for the rest of the pipeline
nudge_snapshot="$working"
working='[]'

# ─── filter mintmaker-blocked PRs ─────────────────────────────────────────────

while IFS= read -r pr; do
    title=$(echo "$pr" | jq -r '.title')

    # Identify source component from PR title (longest match first).
    # On release branches, nudge PR titles carry a versioned component name
    # (e.g. "update osc-console-plugin-v1-14 to ..."): keep the version
    # suffix so the Mintmaker-block check below matches the exact component
    # variant that open Mintmaker PRs will rebuild.
    source_comp=""
    while IFS= read -r comp; do
        [ -z "$comp" ] && continue
        match=$(echo "$title" | grep -oiE "${comp}(-v[0-9]+-[0-9]+)?($|[^[:alnum:]-])" | head -n1) || true
        if [ -n "$match" ]; then
            # Strip the trailing boundary character (space, comma, ...)
            # captured by the pattern, and normalize to lowercase.
            source_comp=$(echo "$match" | sed -E 's/[^[:alnum:]-]$//' | tr '[:upper:]' '[:lower:]')
            break
        fi
    done <<< "$all_components"

    if [ -n "$source_comp" ] && \
       echo "$mintmaker_components" | grep -qx "$source_comp"; then
        skipped=$(echo "$skipped" | jq --argjson p "$pr" \
            --arg r "source component '$source_comp' is being rebuilt by an open Mintmaker PR" \
            '. + [$p + {"_skip_reason":$r}]')
        continue
    fi

    working=$(echo "$working" | jq --argjson p "$pr" '. + [$p]')
done < <(echo "$nudge_snapshot" | jq -c '.[]')

if [ "$(echo "$working" | jq 'length')" -eq 0 ]; then
    echo "$empty_result" | jq --argjson sk "$skipped" --argjson h "$held" '. + {"skipped":$sk,"held":$h}'
    exit 0
fi

# ─── group by target components, process each group ──────────────────────────

group_keys=$(echo "$working" | \
    jq -r '[.[].components | sort | join(",")] | unique | .[]')

while IFS= read -r group_key; do
    if [ -z "$group_key" ]; then
        while IFS= read -r pr; do
            skipped=$(echo "$skipped" | jq --argjson p "$pr" \
                '. + [$p + {"_skip_reason":"no components detected"}]')
        done < <(echo "$working" | jq -c '[.[] | select((.components | length) == 0)] | .[]')
        continue
    fi

    # PRs in this group, sorted by PR number (ascending); lowest = held-back
    group=$(echo "$working" | jq --arg k "$group_key" \
        '[.[] | select((.components | sort | join(",")) == $k)] | sort_by(.pr)')
    count=$(echo "$group" | jq 'length')

    hb_pr=$(echo "$group"     | jq '.[0]')
    hb_repo=$(echo "$hb_pr"   | jq -r '.repo')
    hb_num=$(echo "$hb_pr"    | jq -r '.pr')
    hb_branch=$(echo "$hb_pr" | jq -r '.base_branch')
    comps_str=$(echo "$hb_pr" | jq -r '.components | join(" ")')
    gh_repo=$(repo_to_github "$hb_repo")

    if [ "$count" -eq 1 ]; then
        # ── single-PR group (solo or held-back whose peers have all merged) ──

        pr="$hb_pr"
        has_ok=$(echo "$pr"    | jq -r '.has_ok_to_test')
        has_lgtm=$(echo "$pr"  | jq -r '.has_lgtm')
        build_ok=$(echo "$pr"  | jq -r '.build_checks_passed')
        pending=$(echo "$pr"   | jq -r '.pending_checks')
        other_n=$(echo "$pr"   | jq -r '.other_checks_failed | length')
        is_osc_devel=false
        [ "$hb_repo" = "osc" ] && [ "$hb_branch" = "devel" ] && is_osc_devel=true

        # Merge safety must pass before we label or merge a solo PR
        safety=$("$SCRIPT_DIR/check-merge-safety.sh" \
            --components "$comps_str" \
            --repo "$gh_repo" --branch "$hb_branch" \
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
            label_success=false
            if [ "$DRY_RUN" = true ]; then
                label_success=true
            elif "$SCRIPT_DIR/label-pr.sh" --repo "$hb_repo" --pr "$hb_num" \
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

        # ok-to-test is already set; check if checks are passing
        if [ "$pending" -gt 0 ] || [ "$build_ok" != "true" ] || [ "$other_n" -gt 0 ]; then
            pending_str=$(echo "$pr" | jq -r '.pending_checks')
            build_failed=$(echo "$pr" | jq -r '.build_checks_failed | join(", ")')
            other_names=$(echo "$pr" | jq -r '.other_checks_failed | join(", ")')
            if [ "$pending_str" -gt 0 ]; then
                reason="${pending_str} check(s) still pending"
            elif [ "$build_ok" != "true" ]; then
                reason="build checks failed: ${build_failed}"
            else
                reason="developer verification needed — other checks failed: ${other_names}"
            fi
            skipped=$(echo "$skipped" | jq --argjson p "$pr" --arg r "$reason" \
                '. + [$p + {"_skip_reason":$r}]')
            continue
        fi

        if [ "$is_osc_devel" = "true" ]; then
            skipped=$(echo "$skipped" | jq --argjson p "$pr" \
                '. + [$p + {"_skip_reason":"waiting for auto-merge"}]')
        elif [ "$has_lgtm" = "false" ]; then
            label_success=false
            if [ "$DRY_RUN" = true ]; then
                label_success=true
            elif "$SCRIPT_DIR/label-pr.sh" --repo "$hb_repo" --pr "$hb_num" \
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
        else
            if [ "$DRY_RUN" = false ]; then
                head_sha=$(echo "$pr" | jq -r '.head_sha // ""')
                result=$("$SCRIPT_DIR/merge-pr.sh" --repo "$hb_repo" --pr "$hb_num" \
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
        fi

    else
        # ── multi-PR group ────────────────────────────────────────────────────

        # Safety check once for the whole group (uses held-back PR's branch/repo)
        safety=$("$SCRIPT_DIR/check-merge-safety.sh" \
            --components "$comps_str" \
            --repo "$gh_repo" --branch "$hb_branch" \
            2>/dev/null) || \
            safety='{"safe_to_merge":false,"blocking":[{"reason":"safety check failed"}]}'
        safe=$(echo "$safety"    | jq -r '.safe_to_merge')
        blocking=$(echo "$safety" | jq '.blocking')

        # Label ok-to-test on all non-held-back PRs that need it, but only
        # when safe — osc/devel PRs auto-merge on ok-to-test, so labelling
        # before the safety check could bypass the guard.
        if [ "$safe" = "true" ]; then
            while IFS= read -r pr; do
                repo=$(echo "$pr" | jq -r '.repo')
                num=$(echo "$pr"  | jq -r '.pr')
                [ "$repo" = "$hb_repo" ] && [ "$num" = "$hb_num" ] && continue
                if [ "$(echo "$pr" | jq -r '.has_ok_to_test')" = "false" ]; then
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
                fi
            done < <(echo "$group" | jq -c '.[]')
        fi

        # Process each PR in the group
        while IFS= read -r pr; do
            repo=$(echo "$pr"    | jq -r '.repo')
            num=$(echo "$pr"     | jq -r '.pr')
            branch=$(echo "$pr"  | jq -r '.base_branch')
            has_ok=$(echo "$pr"  | jq -r '.has_ok_to_test')
            has_lgtm=$(echo "$pr" | jq -r '.has_lgtm')
            build_ok=$(echo "$pr" | jq -r '.build_checks_passed')
            pending=$(echo "$pr"  | jq -r '.pending_checks')
            other_n=$(echo "$pr"  | jq -r '.other_checks_failed | length')
            is_osc_devel=false
            [ "$repo" = "osc" ] && [ "$branch" = "devel" ] && is_osc_devel=true

            # Held-back PR: register and skip
            if [ "$repo" = "$hb_repo" ] && [ "$num" = "$hb_num" ]; then
                held_back=$(echo "$held_back" | jq --argjson p "$pr" \
                    '. + [$p + {"_held_reason":"waiting for peer PRs to merge first"}]')
                continue
            fi

            # PRs without ok-to-test: handled by labelling loop when safe,
            # otherwise record as skipped with blocking reason
            if [ "$has_ok" != "true" ]; then
                if [ "$safe" != "true" ]; then
                    block_reason=$(echo "$blocking" | jq -r '[.[].reason] | join("; ")')
                    skipped=$(echo "$skipped" | jq --argjson p "$pr" --argjson b "$blocking" --arg r "$block_reason" \
                        '. + [$p + {"_skip_reason":$r,"_blocking":$b}]')
                fi
                continue
            fi

            # PRs with ok-to-test but checks not passing
            if [ "$build_ok" != "true" ] || [ "$pending" -gt 0 ] || [ "$other_n" -gt 0 ]; then
                if [ "$pending" -gt 0 ]; then
                    reason="${pending} check(s) still pending"
                elif [ "$build_ok" != "true" ]; then
                    build_failed=$(echo "$pr" | jq -r '.build_checks_failed | join(", ")')
                    reason="build checks failed: ${build_failed}"
                else
                    other_names=$(echo "$pr" | jq -r '.other_checks_failed | join(", ")')
                    reason="developer verification needed — other checks failed: ${other_names}"
                fi
                skipped=$(echo "$skipped" | jq --argjson p "$pr" --arg r "$reason" \
                    '. + [$p + {"_skip_reason":$r}]')
                continue
            fi

            # osc/devel: auto-merge, only ok-to-test needed
            if [ "$is_osc_devel" = "true" ]; then
                skipped=$(echo "$skipped" | jq --argjson p "$pr" \
                    '. + [$p + {"_skip_reason":"waiting for auto-merge"}]')
                continue
            fi

            if [ "$safe" != "true" ]; then
                block_reason=$(echo "$blocking" | jq -r '[.[].reason] | join("; ")')
                skipped=$(echo "$skipped" | jq --argjson p "$pr" --argjson b "$blocking" --arg r "$block_reason" \
                    '. + [$p + {"_skip_reason":$r,"_blocking":$b}]')
                continue
            fi

            # Apply lgtm + merge in same run (intentional for multi-PR groups)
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
                    continue
                fi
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
        done < <(echo "$group" | jq -c '.[]')
    fi
done <<< "$group_keys"

# ─── output ──────────────────────────────────────────────────────────────────

jq -n \
    --argjson labelled  "$labelled"  \
    --argjson merged    "$merged"    \
    --argjson held_back "$held_back" \
    --argjson skipped   "$skipped"   \
    --argjson held      "$held"      \
    '{"labelled":$labelled,"merged":$merged,"held_back":$held_back,"skipped":$skipped,"held":$held}'
