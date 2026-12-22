#!/bin/bash
# Attempt to fix a failed Mintmaker PR by refreshing its RPM lockfiles.
#
# When a base-image update PR fails its Konflux component build because the
# pinned RPM lockfile (rpms.lock.yaml / rpms.in.yaml) is stale for the new
# base image, this helper:
#   1. checks that the PR's title matches a base image update family
#      (mintmaker-titles.sh) and that it is still in a bot-only state
#      (exactly one commit),
#   2. finds, for each requested component, the directory holding the RPM
#      lockfiles (the "rpm" prefetch path in the component's
#      .tekton/<component>-pull-request.yaml of the PR branch),
#   3. checks that the failing task logs really show an RPM install error,
#   4. clones the PR head into a temporary directory, runs the
#      update-rpms-lock.sh utility from each lockfile directory,
#   5. verifies that the only changes are the lockfile files (rpms.in.yaml,
#      rpms.lock.yaml) plus the repository files (redhat.repo, ubi.repo) when
#      the repository already tracks them — untracked redhat.repo/ubi.repo
#      copies produced by the update script are dropped, not committed,
#   6. commits them ("konflux: automated update of the RPM lockfile",
#      with -s) and pushes to the PR branch,
#   7. deletes the temporary clone on normal completion; updater,
#      validation, commit or push failures — and interruptions — keep it
#      for inspection or manual recovery (its path is reported).
#
# The one-commit condition also makes the helper idempotent: once a fix has
# been pushed, the PR has two commits and is never touched again.
#
# Usage: ./fix-rpm-lockfile.sh --repo REPO_NAME --pr PR_NUMBER \
#                              --component COMPONENT [--component ...] \
#                              [--dry-run] [--namespace NAMESPACE]
#
# The caller (process-mintmaker.sh) is responsible for only invoking this on
# Mintmaker PRs (base-image updates); this helper does not re-classify titles.
#
# Output: a single JSON object on stdout:
#   {repo, pr, component: [...], status, reason, ...extras}
# status is one of:
#   fix-needed          (dry-run) all conditions met, would push a fix
#   fix-pushed          fix commit pushed to the PR branch
#   multiple-commits    PR already has more than the bot's single commit
#   not-a-base-image-update  PR is a Mintmaker PR, but not a base image
#                        update (konflux references, digest update, ...)
#   not-applicable      component pipeline has no RPM prefetch / no rpms.in.yaml
#   no-rpm-failure      failing task logs were read and show no RPM install error
#   logs-unavailable    the failing task logs could not be fully retrieved,
#                       or a lookup failed while collecting them
#   no-credentials      required environment variables are not set
#   no-changes          update-rpms-lock.sh produced no changes
#   unexpected-changes  changes outside the allowlist (nothing pushed)
#   update-failed       update-rpms-lock.sh failed
#   push-failed         push failed (nothing merged; branch may have moved)
#   stale-branch        PR head moved between the check and the clone
#   fork-head           PR branch lives in a fork (not supported)
#   error               unexpected internal error
# Diagnostics go to stderr. The tool always exits 0; inspect "status".
#
# Required environment variables (when not --dry-run):
#   ACTIVATION_KEY, ORG_ID, REGISTRY_RH_IO_USERNAME, REGISTRY_RH_IO_PASSWORD
#   (consumed by update-rpms-lock.sh)
# Optional environment variables:
#   BARE_MODE              passed through to update-rpms-lock.sh (default false)
#   UPDATE_RPMS_LOCK_SCRIPT  path to update-rpms-lock.sh
#                           (default: ./update-rpms-lock.sh, resolved relative
#                            to the working directory this tool is invoked in)
#   KUBEARCHIVE_HOST       see get-pipelinerun-logs.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/repos.sh"
source "$SCRIPT_DIR/mintmaker-titles.sh"

# Log patterns indicating a package-install/depsolve failure in the build.
RPM_ERROR_PATTERN='Could not depsolve transaction|Unable to find a match|No match for argument|providers can be installed'

# Files the update script is allowed to touch, inside a lockfile directory.
ALLOWED_BASENAMES="rpms.in.yaml rpms.lock.yaml redhat.repo ubi.repo"

REPO=""
PR=""
COMPONENTS=()
DRY_RUN=false
NAMESPACE="ose-osc-tenant"

usage() {
    grep '^#' "$0" | sed -e 's/^# \{0,1\}//' -e '/^$/d' >&2
    exit 1
}

while [[ $# -gt 0 ]]; do
    case $1 in
        --repo)
            REPO="$2"
            shift 2
            ;;
        --pr)
            PR="$2"
            shift 2
            ;;
        --component)
            COMPONENTS+=("$2")
            shift 2
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --namespace)
            NAMESPACE="$2"
            shift 2
            ;;
        *)
            usage
            ;;
    esac
done

if [[ -z "$REPO" || -z "$PR" || ${#COMPONENTS[@]} -eq 0 ]]; then
    usage
fi
if [[ -z "${REPOS[$REPO]:-}" ]]; then
    echo "Error: Unknown repository '$REPO'" >&2
    echo "Valid repositories: ${!REPOS[*]}" >&2
    exit 1
fi

REPO_URL="${REPOS[$REPO]}"
REPO_SLUG=$(repo_to_github "$REPO")

workdir=$(mktemp -d)
KEEP_WORKDIR=false

cleanup() {
    if [ "$KEEP_WORKDIR" = true ]; then
        echo "Workdir kept for inspection: $workdir" >&2
    else
        rm -rf "$workdir"
    fi
}
trap cleanup EXIT
# Interruptions (Ctrl+C) must not silently destroy the workdir: the lockfile
# update may already have run, and its only trace lives there.
trap 'KEEP_WORKDIR=true; exit 130' INT
trap 'KEEP_WORKDIR=true; exit 143' TERM

# Never hang on an interactive prompt: any missing credential or unknown
# host must fail fast so the caller gets a proper error status.
export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -oBatchMode=yes}"

# JSON output #################################################################

EXTRA='{}'
emit() { # emit STATUS REASON
    jq -n \
        --arg repo "$REPO" \
        --arg pr "$PR" \
        --argjson components "$(printf '%s\n' "${COMPONENTS[@]}" | jq -R . | jq -s .)" \
        --arg status "$1" \
        --arg reason "$2" \
        --argjson extra "$EXTRA" \
        '{repo: $repo, pr: ($pr | tonumber), components: $components,
          status: $status, reason: $reason} + $extra'
}

# ─── 1. PR state and eligibility guards ──────────────────────────────────────

pr_json=$(gh pr view "$PR" --repo "$REPO_URL" \
    --json state,title,commits,headRefName,headRefOid,baseRefName,headRepository,headRepositoryOwner) || {
    emit error "gh pr view failed for $REPO#$PR"
    exit 0
}

state=$(echo "$pr_json" | jq -r '.state')
if [[ "$state" != "OPEN" ]]; then
    emit error "PR is $state, not OPEN"
    exit 0
fi

# Regenerating the lockfiles adapts them to a NEW base image: it only makes
# sense when the PR is itself a base image update. Other Mintmaker families
# (konflux references, image digest updates, lockfile refreshes) are not
# repaired here even when their builds fail with RPM errors. This check
# comes before the commit-count and environment checks so that a
# non-matching PR keeps its plain build-failure reason.
title=$(echo "$pr_json" | jq -r '.title')
if ! is_base_image_update_title "$title"; then
    emit not-a-base-image-update "PR is not a base image update (title: '$title')"
    exit 0
fi

n_commits=$(echo "$pr_json" | jq '.commits | length')
if [[ "$n_commits" -ne 1 ]]; then
    # Also covers the idempotency case: after our own fix push there are 2.
    emit multiple-commits "PR has $n_commits commits (only 1, the bot's, is allowed)"
    exit 0
fi

head_ref=$(echo "$pr_json" | jq -r '.headRefName')
head_oid=$(echo "$pr_json" | jq -r '.headRefOid')
head_slug=$(echo "$pr_json" | jq -r '.headRepositoryOwner.login + "/" + .headRepository.name')

if [[ "$head_slug" != "$REPO_SLUG" ]]; then
    emit fork-head "PR branch lives in $head_slug, not in $REPO_SLUG"
    exit 0
fi

# The .tekton pipeline definitions are parsed with python3 + PyYAML: a broken
# environment must surface as an error, not silently degrade every component
# to not-applicable. It is only reached for PRs that passed the eligibility
# guards, so it never masks the not-a-base-image-update status.
if ! python3 -c 'import yaml' >/dev/null 2>&1; then
    emit error "python3 with the yaml module (PyYAML) is required to parse the .tekton pipelines"
    exit 0
fi

# ─── 2. RPM lockfile directories (from the PR branch's .tekton pipelines) ────

# Fetch a file from the PR branch through the GitHub contents API.
# stdout: the file content. Returns 0 when fetched, 1 when the file is
# absent (HTTP 404), 2 on any other failure (reason also in $workdir/gh-err,
# and echoed to stderr). Callers must not run this in a command substitution
# when they need $workdir/gh-err: a subshell would hide nothing here, but the
# status is the only thing a command substitution would propagate.
# Only a 404 means genuinely absent: transient API failures must not be
# mistaken for a missing pipeline, and not-applicable is reserved for a
# pipeline without rpm prefetch.
fetch_ref_file() { # fetch_ref_file PATH
    local out status
    if out=$(gh api "repos/${REPO_SLUG}/contents/$1" -X GET -f ref="$head_ref" \
            --jq '.content' 2>"$workdir/gh-err"); then
        printf '%s' "$out" | base64 -d
        return 0
    fi
    status=$(grep -oE 'HTTP [0-9]{3}' "$workdir/gh-err" | tail -1)
    if [[ "$status" == "HTTP 404" ]]; then
        return 1
    fi
    cat "$workdir/gh-err" >&2
    return 2
}

parse_rpm_paths() { # parse_rpm_paths YAML_FILE -> JSON {rpm_paths: [..]}
    python3 -c '
import sys, json, yaml

data = yaml.safe_load(open(sys.argv[1])) or {}
spec = data.get("spec") or {}
params = {}
for p in spec.get("params") or []:
    if isinstance(p, dict) and "name" in p:
        params[p["name"]] = p.get("value")

# The parameter is named "prefetch" in recent pipelines and "prefetch-input"
# in older ones (e.g. on the osc-release-v1.13 branches).
pf = params.get("prefetch", params.get("prefetch-input"))
if isinstance(pf, str):
    try:
        pf = json.loads(pf)
    except ValueError:
        pf = None
entries = pf if isinstance(pf, list) else ([pf] if isinstance(pf, dict) else [])

out = []
for e in entries:
    if isinstance(e, dict) and e.get("type") == "rpm" and e.get("path"):
        p = str(e["path"])
        while p.startswith("./"):
            p = p[2:]
        p = p.rstrip("/")
        # "./" (the repository root, written explicitly) must not be
        # dropped by a falsy check: normalize it to ".".
        out.append(p if p else ".")
print(json.dumps({"rpm_paths": sorted(set(out))}))
' "$1"
}

# Classify the working-tree changes made by update-rpms-lock.sh in $repo_dir.
#  - rpms.in.yaml and rpms.lock.yaml in the lockfile directories are always
#    collected;
#  - redhat.repo and ubi.repo are collected only when git already tracks
#    them: the update script copies both out of the container, but they are
#    not needed in every repository, and adding an untracked one to the fix
#    commit is unwanted — such files are deleted instead;
#  - anything else is reported as disallowed.
# Sets the globals changed_files (JSON array of paths) and disallowed (text).
collect_changes() {
    local allowed_paths='[]'
    local dir base entry status path orig

    for dir in "${rpm_dir_list[@]}"; do
        for base in $ALLOWED_BASENAMES; do
            # Root lockfiles ("." directory) appear as bare paths in
            # git status; directory ones as dir/file.
            if [[ "$dir" == "." ]]; then
                allowed_paths=$(echo "$allowed_paths" | jq --arg p "$base" '. + [$p]')
            else
                allowed_paths=$(echo "$allowed_paths" | jq --arg p "$dir/$base" '. + [$p]')
            fi
        done
    done

    changed_files='[]'
    disallowed=""

    # NUL-delimited git status: paths keep their exact bytes — spaces are
    # part of the path, and nothing is ever quoted.
    while IFS= read -r -d '' entry; do
        status="${entry:0:2}"
        path="${entry:3}"
        if [[ "$status" == R* || "$status" == C* ]]; then
            # Rename/copy entries carry the original path in a second
            # NUL-delimited field: consume it and flag the entry — renames
            # are not expected from the update script.
            read -r -d '' orig || true
            disallowed+="rename/copy: ${entry}"$'\n'
            continue
        fi
        # Untracked redhat.repo / ubi.repo are byproducts of the update
        # script: drop them instead of committing them. Both the bare
        # (repository root) and directory-prefixed forms must match.
        if [[ "$status" == "??" ]]; then
            case "$path" in
                */ubi.repo|ubi.repo|*/redhat.repo|redhat.repo)
                    rm -f -- "$repo_dir/$path"
                    continue
                    ;;
            esac
        fi
        if echo "$allowed_paths" | jq -e --arg p "$path" 'index($p) != null' >/dev/null; then
            changed_files=$(echo "$changed_files" | jq --arg p "$path" '. + [$p]')
        else
            disallowed+="$entry"$'\n'
        fi
    done < <(git -C "$repo_dir" status --porcelain -z)
}

rpm_dirs='[]'
pipelineruns='{}'
unresolved_components=()

for component in "${COMPONENTS[@]}"; do
    # Pipeline files drop the version suffix (osc-caa-v1-13 -> osc-caa)
    candidates=("${component}-pull-request.yaml")
    nover=$(sed -E 's/-v[0-9]+-[0-9]+$//' <<< "$component")
    [[ "$nover" != "$component" ]] && candidates+=("${nover}-pull-request.yaml")

    yaml_file=""
    for cand in "${candidates[@]}"; do
        rc=0
        # No command substitution: the fetched content goes through a file,
        # so the function's exit status is directly usable here.
        fetch_ref_file ".tekton/$cand" > "$workdir/fetched" || rc=$?
        if [[ "$rc" -eq 0 ]]; then
            yaml_file="$workdir/pipeline-${component}.yaml"
            mv "$workdir/fetched" "$yaml_file"
            break
        elif [[ "$rc" -eq 1 ]]; then
            continue
        else
            # A GitHub API failure must not be reported as not-applicable.
            emit error "GitHub API failure while fetching '.tekton/$cand' for component $component: $(tail -1 "$workdir/gh-err")"
            exit 0
        fi
    done

    if [[ -z "$yaml_file" ]]; then
        echo "No pipeline file found for component $component (tried: ${candidates[*]})" >&2
        unresolved_components+=("$component")
        continue
    fi

    parsed=$(parse_rpm_paths "$yaml_file") || parsed=''
    if [[ -z "$parsed" ]]; then
        # With PyYAML validated at startup, a parse failure is unexpected:
        # surface it instead of degrading to not-applicable.
        emit error "failed to parse the pipeline file for component $component"
        exit 0
    fi
    dirs=$(echo "$parsed" | jq '[.rpm_paths[]]')
    if [[ "$(echo "$dirs" | jq 'length')" -eq 0 ]]; then
        echo "Component $component has no rpm prefetch in its pipeline" >&2
        unresolved_components+=("$component")
        continue
    fi

    # The update script runs from the directory containing rpms.in.yaml.
    missing=0
    # Delimiter-safe iteration: an rpm directory is one path, spaces
    # included.
    mapfile -t dir_list < <(echo "$dirs" | jq -r '.[]')
    for dir in "${dir_list[@]}"; do
        rc=0
        fetch_ref_file "${dir}/rpms.in.yaml" >/dev/null || rc=$?
        if [[ "$rc" -eq 1 ]]; then
            echo "rpms.in.yaml not found in '$dir' for component $component" >&2
            missing=1
        elif [[ "$rc" -ne 0 ]]; then
            emit error "GitHub API failure while probing 'rpms.in.yaml' in '$dir' for component $component: $(tail -1 "$workdir/gh-err")"
            exit 0
        fi
    done
    if [[ "$missing" -ne 0 ]]; then
        unresolved_components+=("$component")
        continue
    fi

    rpm_dirs=$(echo "$rpm_dirs" "$dirs" | jq -s 'add | unique')
done

if [[ "${#unresolved_components[@]}" -gt 0 ]]; then
    EXTRA=$(jq -n --argjson r "$rpm_dirs" --argjson u "$(printf '%s\n' "${unresolved_components[@]}" | jq -R . | jq -s .)" \
        '{rpm_dirs: $r, skipped_components: $u} + $extra' --argjson extra "$EXTRA")
    # If nothing else remains, report and stop.
    if [[ "$(echo "$rpm_dirs" | jq 'length')" -eq 0 ]]; then
        emit not-applicable "No RPM lockfile directory for ${unresolved_components[*]}"
        exit 0
    fi
    echo "Continuing with components that do have RPM lockfiles" >&2
fi

if [[ "$(echo "$rpm_dirs" | jq 'length')" -eq 0 ]]; then
    emit not-applicable "No RPM lockfile directory found for the requested components"
    exit 0
fi

# Delimiter-safe view of the lockfile directories: the JSON stays the
# source of truth for reporting, this array for iteration (a directory is
# one path, spaces included).
mapfile -t rpm_dir_list < <(echo "$rpm_dirs" | jq -r '.[]')

# ─── 3. Failing task logs must show an RPM install error ─────────────────────

evidence=""
logs_found=false
rpm_failure=false
lookup_failed=false

for component in "${COMPONENTS[@]}"; do
    # Skip unresolved components handled above
    case " ${unresolved_components[*]-} " in
        *" $component "*) continue ;;
    esac

    # Each lookup failure is tracked separately from an empty answer: a
    # failure means part of the evidence could not be read, and the final
    # classification must not claim the absence of an RPM failure then.
    if ! pipelinerun=$("$SCRIPT_DIR/get-pipelinerun-logs.sh" resolve \
            --repo "$REPO" --pr "$PR" --component "$component" \
            --namespace "$NAMESPACE"); then
        lookup_failed=true
        continue
    fi
    pipelineruns=$(echo "$pipelineruns" | jq --arg c "$component" --arg p "$pipelinerun" '. + {($c): $p}')

    ft_rc=0
    failing_tasks=$("$SCRIPT_DIR/get-pipelinerun-logs.sh" failing-tasks \
            --pipelinerun "$pipelinerun" --namespace "$NAMESPACE") || ft_rc=$?
    if [[ "$ft_rc" -eq 2 ]]; then
        lookup_failed=true
        continue
    fi
    if [[ "$ft_rc" -eq 3 ]]; then
        # The taskrun list is incomplete, but still inspected: an available
        # log with an RPM match must retain the repair path.
        lookup_failed=true
    fi

    while IFS=$'\t' read -r task pod; do
        [[ -z "$task" ]] && continue
        if ! containers=$("$SCRIPT_DIR/get-pipelinerun-logs.sh" containers \
                --pipelinerun "$pipelinerun" --pod "$pod" --namespace "$NAMESPACE"); then
            lookup_failed=true
            continue
        fi

        while IFS= read -r c; do
            [[ -z "$c" ]] && continue
            log_rc=0
            log=$("$SCRIPT_DIR/get-pipelinerun-logs.sh" log \
                    --pipelinerun "$pipelinerun" --pod "$pod" --container "$c" \
                    --namespace "$NAMESPACE") || log_rc=$?
            case "$log_rc" in
                0|3)
                    # The log is available — possibly empty, which is still a
                    # valid answer from a container that produced no output.
                    # Exit 3 additionally means the lookup was incomplete.
                    logs_found=true
                    if [[ "$log_rc" -eq 3 ]]; then
                        lookup_failed=true
                    fi
                    match=$(grep -m 3 -E "$RPM_ERROR_PATTERN" <<< "$log" || true)
                    if [[ -n "$match" ]]; then
                        rpm_failure=true
                        line=$(grep -m 1 -E "$RPM_ERROR_PATTERN" <<< "$log" | cut -c1-200)
                        evidence+="${c}: ${line}"$'\n'
                    fi
                    ;;
                *)
                    lookup_failed=true
                    ;;
            esac
        done <<< "$containers"
    done <<< "$(echo "$failing_tasks" | jq -r '.[] | [.name, .pod] | @tsv')"
done

if [[ "$rpm_failure" != true ]]; then
    if [[ "$lookup_failed" = true ]]; then
        EXTRA=$(jq -n --argjson r "$rpm_dirs" '{rpm_dirs: $r} + $extra' --argjson extra "$EXTRA")
        emit logs-unavailable "Some pipeline, task, container or log lookups failed while collecting the failing task logs; the absence of an RPM error cannot be verified"
        exit 0
    fi
    if [[ "$logs_found" != true ]]; then
        EXTRA=$(jq -n --argjson r "$rpm_dirs" '{rpm_dirs: $r} + $extra' --argjson extra "$EXTRA")
        emit logs-unavailable "Pipeline logs for the failing tasks could not be retrieved (pruned from the cluster and not archived yet?)"
        exit 0
    fi
    EXTRA=$(jq -n --argjson r "$rpm_dirs" '{rpm_dirs: $r} + $extra' --argjson extra "$EXTRA")
    emit no-rpm-failure "Failing task logs do not show an RPM install/depsolve error"
    exit 0
fi

EXTRA=$(jq -n --argjson r "$rpm_dirs" \
    --arg pi "$(echo "$pipelineruns" | jq -r 'to_entries | map(.key+"="+.value) | join(", ")')" \
    --arg e "$evidence" \
    '{rpm_dirs: $r, pipelineruns: $pi, evidence: $e} + $extra' --argjson extra "$EXTRA")

if [[ "$DRY_RUN" = true ]]; then
    emit fix-needed "RPM lockfile fix would be applied: update dirs [$(echo "$rpm_dirs" | jq -r 'join(", ")')] and push to '$head_ref'"
    exit 0
fi

# ─── 4. Credentials ──────────────────────────────────────────────────────────

missing_vars=""
for var in ACTIVATION_KEY ORG_ID REGISTRY_RH_IO_USERNAME REGISTRY_RH_IO_PASSWORD; do
    if [[ -z "${!var:-}" ]]; then
        missing_vars+="$var "
    fi
done
if [[ -n "$missing_vars" ]]; then
    emit no-credentials "Required environment variables not set: $missing_vars"
    exit 0
fi

update_script="${UPDATE_RPMS_LOCK_SCRIPT:-./update-rpms-lock.sh}"
if [[ ! -f "$update_script" ]]; then
    emit error "update-rpms-lock.sh not found at '$update_script' (set UPDATE_RPMS_LOCK_SCRIPT)"
    exit 0
fi
# Absolute path: the script is invoked after a cd into the lockfile directory
# inside the cloned repository, where './update-rpms-lock.sh' would not resolve.
update_script=$(realpath -m -- "$update_script")

# ─── 5. Temporary clone of the PR head ───────────────────────────────────────

repo_dir="$workdir/repo"
git clone --quiet --depth 1 "$REPO_URL" "$repo_dir" >/dev/null 2>&1 || {
    emit error "git clone failed for $REPO_URL"
    exit 0
}
git -C "$repo_dir" fetch --quiet --depth 5 origin "pull/$PR/head" >/dev/null 2>&1 || {
    emit error "git fetch of pull/$PR/head failed"
    exit 0
}
git -C "$repo_dir" checkout --quiet "$head_oid" 2>/dev/null || {
    emit stale-branch "PR head has moved since the status was checked (was $head_oid)"
    exit 0
}

# ─── 6. Run update-rpms-lock.sh in each lockfile directory ───────────────────

run_log="$workdir/update-rpms-lock-output.log"
for dir in "${rpm_dir_list[@]}"; do
    echo "=== update-rpms-lock.sh in $dir ===" >> "$run_log"
    if ! (cd "$repo_dir/$dir" && bash "$update_script" >>"$run_log" 2>&1); then
        KEEP_WORKDIR=true
        emit update-failed "update-rpms-lock.sh failed in '$dir' (log kept: $run_log)"
        exit 0
    fi
done

# ─── 7. Verify the changes are only the expected lockfile files ──────────────

collect_changes

n_changed=$(echo "$changed_files" | jq 'length')
if [[ -n "$disallowed" ]]; then
    KEEP_WORKDIR=true
    EXTRA=$(jq -n --arg d "$disallowed" --argjson cf "$changed_files" \
        '{disallowed_changes: $d, allowed_changes: $cf} + $extra' --argjson extra "$EXTRA")
    emit unexpected-changes "update-rpms-lock.sh touched files outside the allowlist ($ALLOWED_BASENAMES); nothing was pushed (workdir kept)"
    exit 0
fi
if [[ "$n_changed" -eq 0 ]]; then
    EXTRA=$(jq -n --argjson cf "$changed_files" '{allowed_changes: $cf} + $extra' --argjson extra "$EXTRA")
    emit no-changes "update-rpms-lock.sh produced no changes (lockfile already up to date?)"
    exit 0
fi

# ─── 8. Commit and push ──────────────────────────────────────────────────────

# Delimiter-safe staging: one path per array entry, spaces included.
mapfile -t add_paths < <(echo "$changed_files" | jq -r '.[]')
if [[ "${#add_paths[@]}" -eq 0 ]]; then
    # Guards against staging everything by accident: "git add --" with no
    # pathspec would stage every tracked change.
    KEEP_WORKDIR=true
    emit error "no paths to stage (changed_files parse failure?) (workdir kept: $workdir)"
    exit 0
fi
git -C "$repo_dir" add -- "${add_paths[@]}" >/dev/null 2>&1 || {
    KEEP_WORKDIR=true
    emit error "git add failed (workdir kept: $workdir)"
    exit 0
}
if ! git -C "$repo_dir" commit --quiet -s -m "konflux: automated update of the RPM lockfile" \
        >>"$run_log" 2>&1; then
    KEEP_WORKDIR=true
    emit error "git commit failed (log kept: $run_log)"
    exit 0
fi

push_err="$workdir/push.err"
# Push over SSH: the repos.sh URLs are HTTPS, but interactive GitHub
# credentials are not part of this workflow (SSH keys are).
push_url=$(repo_to_ssh "$REPO")
if [[ -z "$push_url" ]]; then
    KEEP_WORKDIR=true
    emit error "could not build an SSH push URL for '$REPO' (workdir kept: $workdir)"
    exit 0
fi
if git -C "$repo_dir" push --quiet "$push_url" "HEAD:refs/heads/$head_ref" 2>"$push_err"; then
    new_sha=$(git -C "$repo_dir" rev-parse HEAD)
    EXTRA=$(jq -n --arg b "$head_ref" --arg s "$new_sha" --argjson cf "$changed_files" \
        '{pushed_branch: $b, pushed_sha: $s, changed_files: $cf} + $extra' --argjson extra "$EXTRA")
    emit fix-pushed "RPM lockfile fix pushed to '$head_ref' ($new_sha); the Konflux build will re-run"
else
    # Keep the workdir: the fix commit exists only there, and may be pushed
    # by hand once the problem is understood.
    KEEP_WORKDIR=true
    EXTRA=$(jq -n --arg m "$(tail -5 "$push_err")" \
        --arg w "$workdir" \
        '{push_error: $m, workdir: $w} + $extra' --argjson extra "$EXTRA")
    emit push-failed "git push to '$head_ref' failed — workdir kept: $workdir (the fix commit can be pushed by hand)"
fi
