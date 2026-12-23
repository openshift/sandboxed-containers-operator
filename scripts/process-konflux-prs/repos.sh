# Shared repository registry for the Konflux PR processing scripts.
#
# This file is meant to be sourced (not executed) by the scripts that need
# to map a repository short name to its GitHub location. It is the single
# place to update when adding or removing a repository from the process.
#
# It provides:
#   - REPOS:          associative array, short name → GitHub URL
#   - repo_to_github: function, short name → "owner/repo" slug
#                     (prints an empty string for unknown names)
#   - repo_to_ssh:    function, short name → "git@github.com:owner/repo.git"
#                     push URL (prints an empty string for unknown names)
#
# The GitHub slug is derived from the URL, so the URLs must remain
# https://github.com/ addresses.

declare -A REPOS=(
    ["kata-containers"]="https://github.com/openshift/kata-containers"
    ["cloud-api-adaptor"]="https://github.com/openshift/cloud-api-adaptor"
    ["compute-artifacts"]="https://github.com/openshift/confidential-compute-artifacts"
    ["podvm-scripts"]="https://github.com/confidential-devhub/coco-podvm-scripts"
    ["osc"]="https://github.com/openshift/sandboxed-containers-operator"
    ["osc-console-plugin"]="https://github.com/openshift/osc-console-plugin"
    ["coco-console-plugin"]="https://github.com/openshift/coco-console-plugin"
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

# Map a repository short name to its SSH push URL (git@github.com:owner/repo.git).
# Prints an empty string for unknown short names or non-GitHub URLs.
repo_to_ssh() {
    local url="${REPOS[$1]:-}"
    case "$url" in
        https://github.com/*) echo "git@github.com:${url#https://github.com/}.git" ;;
        *)                    echo "" ;;
    esac
}
