#!/bin/bash
# Resolve a PR's Konflux pipelinerun and fetch its failing task logs.
#
# Pipelineruns are pruned from the cluster quickly (max-keep-rruns=3, roughly
# one hour under load), so logs are fetched from KubeArchive when the live
# objects are gone. KubeArchive serves the very same REST paths as the
# Kubernetes API, from a dedicated route, with the regular `oc` token.
#
# Usage:
#   get-pipelinerun-logs.sh resolve --repo REPO_NAME --pr PR --component COMPONENT
#       Prints the pipelinerun name of the component's on-pull-request check.
#       The name is taken from the GitHub check-run detailsUrl, so it keeps
#       working after the pipelinerun has been pruned from the cluster.
#
#   get-pipelinerun-logs.sh describe --pipelinerun NAME
#                                      | --repo REPO_NAME --pr PR --component COMPONENT
#       Prints the full pipelinerun manifest JSON. Tries the live cluster first,
#       then KubeArchive. Errors out when the run can be found in neither.
#
#   get-pipelinerun-logs.sh failing-tasks --pipelinerun NAME
#       Prints a JSON array of the pipelinerun's TaskRuns that did not succeed:
#       [{name, pod, reason}, ...]  (pod = status.podName)
#       Exit codes: 0 = complete answer (live and archive both answered, or
#                   the merged list is authoritative), 2 = neither source
#                   yielded data (no live answer and no successful archive
#                   page), 3 = incomplete (a source or a pagination step
#                   failed; whatever is collected is printed, a no-match
#                   verdict must not be treated as conclusive).
#
#   get-pipelinerun-logs.sh log --pipelinerun NAME --pod POD --container CONTAINER
#       Prints the pod/container log to stdout. Tries the live cluster first,
#       then KubeArchive. Exit codes: 0 = the log is available (possibly
#       empty — an empty log is still a log), 1 = unavailable (nothing could
#       be queried), 3 = incomplete (empty live answer with an unreachable
#       archive: the real content may be missed).
#
#   get-pipelinerun-logs.sh containers --pipelinerun NAME --pod POD
#       Prints the pod's container names to stdout (from the pod manifest),
#       one per row. Tries the live cluster first, then KubeArchive.
#       Exit codes: 0 = listed, 2 = neither source yielded the pod.
#
# Options:
#   --namespace NAMESPACE   Konflux tenant namespace (default: ose-osc-tenant)
#   --kubearchive URL       KubeArchive API server URL. Default: the route on
#                           stone-prd-rh01 (override with $KUBEARCHIVE_HOST).
#
# Note: resolving requires `gh`; live fetches require `oc`; archived fetches
# require `oc` for the token ($(oc whoami -t)).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/repos.sh"

DEFAULT_KUBEARCHIVE_HOST="https://kubearchive-api-server-product-kubearchive.apps.stone-prd-rh01.pg1f.p1.openshiftapps.com"

NAMESPACE="ose-osc-tenant"

usage() {
    grep '^#' "$0" | sed -e 's/^# \{0,1\}//' -e '/^$/d' >&2
    exit 1
}

COMMAND=""
REPO=""
PR=""
COMPONENT=""
PIPELINERUN=""
POD=""
CONTAINER=""

while [[ $# -gt 0 ]]; do
    case $1 in
        resolve|failing-tasks|log|containers|describe)
            COMMAND="$1"
            shift
            ;;
        --repo)
            REPO="$2"
            shift 2
            ;;
        --pr)
            PR="$2"
            shift 2
            ;;
        --component)
            COMPONENT="$2"
            shift 2
            ;;
        --pipelinerun)
            PIPELINERUN="$2"
            shift 2
            ;;
        --pod)
            POD="$2"
            shift 2
            ;;
        --container)
            CONTAINER="$2"
            shift 2
            ;;
        --namespace)
            NAMESPACE="$2"
            shift 2
            ;;
        --kubearchive)
            KUBEARCHIVE_HOST="$2"
            shift 2
            ;;
        *)
            usage
            ;;
    esac
done

[[ -z "$COMMAND" ]] && usage

# KubeArchive REST helpers ####################################################

ka_curl() {
    # GET a KubeArchive path; prints the response body. Uses the current
    # OpenShift token. Does not print the token itself.
    # --fail makes curl exit non-zero on HTTP errors without printing the
    # error body to stdout; --show-error keeps the reason on stderr.
    local path="$1"
    curl -sfS --max-time 30 \
        -H "Authorization: Bearer $(oc whoami -t)" \
        "${KUBEARCHIVE_HOST:-${DEFAULT_KUBEARCHIVE_HOST}}${path}"
}

# GET a KubeArchive path into $KA_BODY_FILE and print the HTTP status code
# on stdout (000 when the request itself failed). The body is read from
# $KA_BODY_FILE by the caller: printing the code keeps this safe to call in
# a command substitution, unlike a side-effect variable.
# Unlike ka_curl, HTTP error responses do not fail the command: callers can
# tell "not archived" (404) from an unreachable archive.
KA_BODY_FILE=$(mktemp)
trap 'rm -f "$KA_BODY_FILE"' EXIT
ka_fetch_status() { # ka_fetch_status PATH -> HTTP code on stdout, body in $KA_BODY_FILE
    local path="$1"
    local code
    code=$(curl -sS --max-time 30 \
        -H "Authorization: Bearer $(oc whoami -t)" \
        -o "$KA_BODY_FILE" \
        -w '%{http_code}' \
        "${KUBEARCHIVE_HOST:-${DEFAULT_KUBEARCHIVE_HOST}}${path}") || code=000
    echo "$code"
}

# Merge live and archived TaskRun lists. During pruning, part of a run's
# taskruns may already be deleted (and archived) while the rest is still
# live, so the two sources are always combined. Live state wins for
# duplicates (unique_by keeps the first occurrence of each resource).
# The payloads are piped to jq: full TaskRun lists are far too large for
# command-line arguments (E2BIG).
merge_taskruns() { # merge_taskruns LIVE_JSON ARCHIVED_JSON -> merged list JSON
    printf '%s\n%s\n' "$1" "$2" | jq -s '
        {items: ((.[0].items // []) + (.[1].items // [])) | unique_by(.metadata.uid)}'
}

# resolve #####################################################################

# Resolve a PR's component check to its pipelinerun name.
# The on-pull-request check run carries the pipelinerun URL in its detailsUrl,
# which survives the pruning of the pipelinerun from the cluster.
# Args: repo (short name), pr, component. Prints the pipelinerun name.
resolve_pipelinerun() {
    local repo="$1" pr="$2" component="$3"

    if [[ -z "${REPOS[$repo]:-}" ]]; then
        echo "Error: Unknown repository '$repo'" >&2
        echo "Valid repositories: ${!REPOS[*]}" >&2
        return 1
    fi

    local check_name="Red Hat Konflux / ${component}-on-pull-request"

    # When the check has run several times, the rollup may hold several
    # entries with the same name: pick the deciding one — an unfinished run
    # (it supersedes the previous ones), else the most recently completed.
    local details_url
    details_url=$(gh pr view "$pr" --repo "${REPOS[$repo]}" \
        --json statusCheckRollup \
        --jq "[.statusCheckRollup[]? | select(.name == \"$check_name\")]
              | if (map(select(.status != \"COMPLETED\")) | length) > 0 then
                    map(select(.status != \"COMPLETED\")) | sort_by(.startedAt // \"\") | last
                else
                    sort_by(.completedAt // .startedAt // \"\") | last
                end
              | .detailsUrl // empty")

    if [[ -z "$details_url" ]]; then
        echo "Error: no check named '$check_name' found on $repo#$pr" >&2
        return 1
    fi

    # detailsUrl = https://konflux-ui.../ns/<namespace>/pipelinerun/<name>
    local pipelinerun="${details_url##*/}"
    if [[ -z "$pipelinerun" || "$pipelinerun" == "$details_url" ]]; then
        echo "Error: could not extract pipelinerun name from '$details_url'" >&2
        return 1
    fi
    echo "$pipelinerun"
}

if [[ "$COMMAND" == "resolve" ]]; then
    if [[ -z "$REPO" || -z "$PR" || -z "$COMPONENT" ]]; then
        echo "Usage: $0 resolve --repo REPO_NAME --pr PR --component COMPONENT" >&2
        exit 1
    fi
    resolve_pipelinerun "$REPO" "$PR" "$COMPONENT"
    exit 0
fi

# describe ####################################################################

if [[ "$COMMAND" == "describe" ]]; then
    if [[ -z "$PIPELINERUN" ]]; then
        if [[ -z "$REPO" || -z "$PR" || -z "$COMPONENT" ]]; then
            echo "Usage: $0 describe --pipelinerun NAME | --repo REPO_NAME --pr PR --component COMPONENT" >&2
            exit 1
        fi
        PIPELINERUN=$(resolve_pipelinerun "$REPO" "$PR" "$COMPONENT") || exit 1
    fi

    # Live cluster first, then KubeArchive.
    pr_json=$(oc get pipelinerun "$PIPELINERUN" -n "$NAMESPACE" -o json 2>/dev/null || true)
    if [[ -z "$pr_json" ]]; then
        # Guarded so an archive lookup failure falls through to the
        # "not found" error below instead of exiting silently.
        pr_json=$(ka_curl "/apis/tekton.dev/v1/namespaces/${NAMESPACE}/pipelineruns/${PIPELINERUN}") || pr_json=""
    fi

    if [[ "$(echo "$pr_json" | jq -r '.kind // ""')" != "PipelineRun" ]]; then
        echo "Error: pipelinerun '$PIPELINERUN' not found in namespace '$NAMESPACE' (live or archived)" >&2
        exit 1
    fi

    echo "$pr_json"
    exit 0
fi

# failing-tasks ###############################################################

if [[ "$COMMAND" == "failing-tasks" ]]; then
    [[ -z "$PIPELINERUN" ]] && { echo "Usage: $0 failing-tasks --pipelinerun NAME" >&2; exit 1; }

    # Live and archived TaskRuns are always merged: during pruning, part of
    # a run's taskruns may already be deleted (and archived) while the rest
    # is still live, and a nonempty live list must not hide the archived
    # ones. A source that answers — even with an empty list — is valid; the
    # command only fails (exit 2) when neither source could be queried, so
    # callers can tell a trustworthy empty list from a failed lookup.
    live_ok=false
    live_taskruns=$(oc get taskruns "--selector=tekton.dev/pipelineRun=${PIPELINERUN}" \
        -n "$NAMESPACE" -o json 2>/dev/null) && live_ok=true || live_taskruns='{"items":[]}'
    archive_ok=false
    archive_yielded=false
    # The archive list may be paginated (k8s-style continue tokens): every
    # page must be collected, or the list silently misses taskruns.
    # archive_ok tracks whether pagination completed; archive_yielded only
    # whether any page succeeded — a partial list is still returned (exit 3),
    # and exit 2 (nothing usable at all) requires that no page ever did.
    archived_taskruns='{"items":[]}'
    base_url="/apis/tekton.dev/v1/namespaces/${NAMESPACE}/taskruns?labelSelector=tekton.dev%2FpipelineRun%3D${PIPELINERUN}"
    page_url="$base_url"
    pages=0
    while :; do
        pages=$((pages + 1))
        if [[ "$pages" -gt 100 ]]; then
            # Safety net against a server that keeps returning tokens.
            archive_ok=false
            break
        fi
        if page=$(ka_curl "$page_url"); then
            archive_yielded=true
            archive_ok=true
            archived_taskruns=$(printf '%s\n%s\n' "$archived_taskruns" "$page" \
                | jq -s '{items: (.[0].items // []) + (.[1].items // [])}')
            continue_token=$(jq -r '.metadata.continue // ""' <<< "$page")
            if [[ -z "$continue_token" ]]; then
                break
            fi
            # The continue token is opaque (it can contain +, / or =): it
            # must be URL-encoded as a query value.
            page_url="${base_url}&continue=$(jq -rn --arg t "$continue_token" '$t|@uri')"
        else
            archive_ok=false
            break
        fi
    done

    if [[ "$live_ok" = false && "$archive_yielded" = false ]]; then
        echo "Error: could not list the taskruns of '$PIPELINERUN' (live or archived)" >&2
        exit 2
    fi

    taskruns=$(merge_taskruns "$live_taskruns" "$archived_taskruns")

    echo "$taskruns" | jq '[.items[] | select(.status.conditions[0].status != "True" or .status.conditions[0].reason != "Succeeded") |
        {
            name: .metadata.name,
            pod: (.status.podName // ""),
            reason: (.status.conditions[0].reason // "Unknown")
        }] | unique_by(.name)'

    if [[ "$live_ok" = false || "$archive_ok" = false ]]; then
        # One source answered and the other failed: the list may be missing
        # taskruns. Report it as incomplete (exit 3) so callers do not
        # treat a no-match verdict as conclusive, while still printing
        # what is available for inspection.
        echo "Warning: incomplete taskrun list for '$PIPELINERUN' (live_ok=$live_ok, archive_ok=$archive_ok)" >&2
        exit 3
    fi
    exit 0
fi

# containers ##################################################################

if [[ "$COMMAND" == "containers" ]]; then
    [[ -z "$PIPELINERUN" || -z "$POD" ]] && { echo "Usage: $0 containers --pipelinerun NAME --pod POD" >&2; exit 1; }

    # Live cluster first, then KubeArchive. Exit 2 when neither source
    # yields the pod, so callers can tell a failed lookup from a pod whose
    # container list is legitimately readable.
    pod=""
    if fetched=$(oc get "pods/${POD}" -n "$NAMESPACE" -o json 2>/dev/null) \
            && [[ "$(echo "$fetched" | jq -r '.kind // ""')" == "Pod" ]]; then
        pod="$fetched"
    fi
    if [[ -z "$pod" ]]; then
        if fetched=$(ka_curl "/api/v1/namespaces/${NAMESPACE}/pods/${POD}") \
                && [[ "$(echo "$fetched" | jq -r '.kind // ""')" == "Pod" ]]; then
            pod="$fetched"
        fi
    fi
    if [[ -z "$pod" ]]; then
        echo "Error: could not get pod '$POD' (live or archived)" >&2
        exit 2
    fi

    containers=$(echo "$pod" | jq -r '.spec.containers[].name // empty')
    if [[ -z "$containers" ]]; then
        echo "Error: pod '$POD' lists no containers" >&2
        exit 2
    fi
    echo "$containers"
    exit 0
fi

# log #########################################################################

if [[ "$COMMAND" == "log" ]]; then
    [[ -z "$PIPELINERUN" || -z "$POD" || -z "$CONTAINER" ]] && { echo "Usage: $0 log --pipelinerun NAME --pod POD --container CONTAINER" >&2; exit 1; }

    # Exit 0 = the log is available, even when it is empty (a container
    # that produced no output has an empty log, which callers must not
    # mistake for a missing one). Exit 1 = no source could be queried.
    #
    # A successful live fetch of a non-empty log short-circuits the
    # archive. Otherwise the archive is consulted: its answer — even an
    # empty one — proves the log location exists, and non-empty archive
    # content is preferred over an empty live answer (which may just mean
    # the pod's logs expired).
    live_log=""
    live_ok=false
    if live_log=$(oc logs "$POD" -c "$CONTAINER" -n "$NAMESPACE" 2>/dev/null); then
        live_ok=true
    else
        live_log=""
    fi
    if [[ "$live_ok" = true && -n "$live_log" ]]; then
        echo "$live_log"
        exit 0
    fi

    http_code=$(ka_fetch_status "/api/v1/namespaces/${NAMESPACE}/pods/${POD}/log?container=${CONTAINER}")
    archived_log=""
    [[ -s "$KA_BODY_FILE" ]] && archived_log=$(cat "$KA_BODY_FILE")
    case "$http_code" in
        200)
            # The archive answered authoritatively: the log is available,
            # even when empty. Non-empty archive content is preferred over
            # an empty live answer (which may just mean the pod's logs
            # expired).
            [[ -n "$archived_log" ]] && echo "$archived_log"
            exit 0
            ;;
        404)
            # The log was not archived (normal for live pods): the live
            # answer stands and is conclusive.
            if [[ "$live_ok" = true ]]; then
                exit 0
            fi
            echo "Error: no log found for pod '$POD' container '$CONTAINER' (live or archived)" >&2
            exit 1
            ;;
        *)
            # The archive could not be consulted: with an empty live answer
            # the real content may be missed, so the lookup is incomplete.
            if [[ "$live_ok" = true ]]; then
                echo "Warning: incomplete log lookup for pod '$POD' container '$CONTAINER' (live empty, archive unreachable: $http_code)" >&2
                exit 3
            fi
            echo "Error: no log found for pod '$POD' container '$CONTAINER' (live or archived)" >&2
            exit 1
            ;;
    esac
fi

echo "Unknown command '$COMMAND'" >&2
usage
