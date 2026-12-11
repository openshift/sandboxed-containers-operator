#!/bin/bash
# Find nudge PRs for a given component
# Usage: ./get-nudge-prs.sh --component COMPONENT_NAME
#
# Outputs JSON array of open nudge PRs that will rebuild the given component
# (the TARGET component). The target components of each PR are read from its
# Konflux status checks, so no static component registry is needed.
# The source component (what was rebuilt upstream) is extracted from the PR
# title and included in the output as "source_component".
# Note: Nudge PR titles mention the SOURCE component (what was rebuilt),
#       not the TARGET component (what is being updated)
# Note: the test-fbc PRs (osc-operator-bundle updates) are included in the
#       search: they carry the konflux-nudge label too, and they are the only
#       PRs that rebuild the osc-test-fbc components.
#
# Limitation: PRs that have not run their build pipeline yet (no ok-to-test
# label, hence no status checks) have no known target components, so they
# cannot be matched and will not appear in the results.

set -euo pipefail

COMPONENT=""

# Get the directory where this script is located
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/repos.sh"

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --component)
            COMPONENT="$2"
            shift 2
            ;;
        *)
            echo "Usage: $0 --component COMPONENT_NAME" >&2
            exit 1
            ;;
    esac
done

if [[ -z "$COMPONENT" ]]; then
    echo "Usage: $0 --component COMPONENT_NAME" >&2
    exit 1
fi

# Snapshot all open nudge PRs with their status (including target components).
# Both regular nudge PRs and test-fbc PRs (osc-operator-bundle updates) are
# needed: the latter are the only PRs that rebuild the osc-test-fbc components,
# but list-prs.sh classifies them as "test-fbc", so a plain --nudge snapshot
# would miss them.
nudge_snapshot=$("$SCRIPT_DIR/snapshot-prs.sh" --nudge)
test_fbc_snapshot=$("$SCRIPT_DIR/snapshot-prs.sh" --test-fbc)
# The two sets are disjoint (classification is exclusive), so a simple
# concatenation cannot produce duplicates.
nudge_snapshot=$(echo "$nudge_snapshot" "$test_fbc_snapshot" | jq -s 'add')

# Build a repo short-name -> URL map for jq
repos_json=$(
    for key in "${!REPOS[@]}"; do
        jq -n --arg k "$key" --arg v "${REPOS[$key]}" '{($k): $v}'
    done | jq -s 'add'
)

# Keep the PRs whose target components include the requested component.
# The source component is parsed from the PR title:
#   "chore(deps): update {source-component} to {digest}"
echo "$nudge_snapshot" | jq --arg target "$COMPONENT" --argjson repos "$repos_json" '
    [ .[] | select(((.components // []) | index($target)) != null) |
      . + {
        url: ($repos[.repo] + "/pull/" + (.pr | tostring)),
        source_component: (
            try (.title | capture("^chore\\(deps\\): update (?<src>.+) to ").src)
            // null
        )
      }
    ]
'
