# Shared repository registry for the Konflux PR processing scripts.
#
# This file is meant to be sourced (not executed) by the scripts that need
# to map a repository short name to its GitHub location. It is the single
# place to update when adding or removing a repository from the process.
#
# It provides:
#   - REPOS:                    associative array, short name → GitHub URL
#   - REPO_PRODUCT:             associative array, short name → product name
#   - PRODUCT_TEST_FBC_BUNDLE:  associative array, product → bundle component
#                               whose digest update marks a nudge PR as a
#                               test-fbc PR for that product
#   - repo_to_github:           function, short name → "owner/repo" slug
#                               (prints an empty string for unknown names)
#   - product_repos:            function, product → short names of its
#                               repositories, one per line
#
# The GitHub slug is derived from the URL, so the URLs must remain
# https://github.com/ addresses.
#
# Every repository declared in REPOS must also have a REPO_PRODUCT entry,
# and every product must declare its test-fbc bundle component in
# PRODUCT_TEST_FBC_BUNDLE: the test-fbc stage of process-konflux-prs.sh is
# gated per product, and list-prs.sh classifies the test-fbc PRs from it.

declare -A REPOS=(
    # OpenShift Sandboxed Containers
    ["kata-containers"]="https://github.com/openshift/kata-containers"
    ["cloud-api-adaptor"]="https://github.com/openshift/cloud-api-adaptor"
    ["compute-artifacts"]="https://github.com/openshift/confidential-compute-artifacts"
    ["podvm-scripts"]="https://github.com/confidential-devhub/coco-podvm-scripts"
    ["osc"]="https://github.com/openshift/sandboxed-containers-operator"
    ["osc-console-plugin"]="https://github.com/openshift/osc-console-plugin"
    ["coco-console-plugin"]="https://github.com/openshift/coco-console-plugin"
    # Red Hat Build of Trustee
    ["trustee"]="https://github.com/openshift/trustee"
    ["trustee-operator"]="https://github.com/openshift/trustee-operator"
    ["trustee-fbc"]="https://github.com/openshift/trustee-fbc"
    ["trustee-console-plugin"]="https://github.com/openshift/trustee-console-plugin"
    # Agent Sandbox
    ["agent-sandbox"]="https://github.com/openshift/kubernetes-sigs-agent-sandbox"
)

declare -A REPO_PRODUCT=(
    ["kata-containers"]="osc"
    ["cloud-api-adaptor"]="osc"
    ["compute-artifacts"]="osc"
    ["podvm-scripts"]="osc"
    ["osc"]="osc"
    ["osc-console-plugin"]="osc"
    ["coco-console-plugin"]="osc"
    ["trustee"]="trustee"
    ["trustee-operator"]="trustee"
    ["trustee-fbc"]="trustee"
    ["trustee-console-plugin"]="trustee"
    ["agent-sandbox"]="agent-sandbox"
)

# A nudge PR titled "chore(deps): update {bundle} to ..." updates the test
# catalog of the product its repository belongs to. Such PRs are classified
# as test-fbc and processed separately from the regular nudge flow (see
# process-test-fbc.sh).
declare -A PRODUCT_TEST_FBC_BUNDLE=(
    ["osc"]="osc-operator-bundle"
    ["trustee"]="trustee-operator-bundle"
    ["agent-sandbox"]="agent-sandbox-bundle"
)

# Map a repository short name to its "owner/repo" GitHub slug.
# Prints an empty string for unknown short names or non-GitHub URLs.
repo_to_github() {
    local url="${REPOS[$1]:-}"
    case "$url" in
        https://github.com/*) echo "${url#https://github.com/}" ;;
        *)                    echo "" ;;
    esac
}

# Print the short names of all repositories belonging to a product,
# one per line. Prints nothing for unknown products.
product_repos() {
    local product="$1" name
    for name in "${!REPO_PRODUCT[@]}"; do
        if [ "${REPO_PRODUCT[$name]}" = "$product" ]; then
            echo "$name"
        fi
    done
    return 0
}
