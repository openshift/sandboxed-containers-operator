# Shared Mintmaker PR title patterns.
#
# This file is meant to be sourced (not executed). It is the single source
# of truth for the PR-title families that Mintmaker/renovate generates in
# our repositories, used by list-prs.sh (PR classification) and
# fix-rpm-lockfile.sh (RPM lockfile auto-fix eligibility).
#
# NOTE: each family must keep both the "chore(deps): ..." and "Update ..."
# forms: Mintmaker changed its title capitalization over time, and grouped
# updates (renovate.json groupName) use their own titles. Mintmaker keeps
# using the single-image title when only one image needs to be updated.

# True when the title matches a base image update family: the base image
# (FROM) of a container file is bumped. Regenerating the RPM lockfiles
# only makes sense for these PRs — the lockfile must follow the new base
# image.
is_base_image_update_title() {
    local title="$1"
    [[ "$title" == "chore(deps): update registry.access.redhat.com/ubi9"* ]] && return 0
    [[ "$title" == "chore(deps): update registry.access.redhat.com/ubi10"* ]] && return 0
    [[ "$title" == "chore(deps): update registry.redhat.io/rhel9/rhel-bootc"* ]] && return 0
    [[ "$title" == "chore(deps): update registry.redhat.io/ubi9"* ]] && return 0
    [[ "$title" == "Update registry.access.redhat.com/ubi9"* ]] && return 0
    [[ "$title" == "Update registry.access.redhat.com/ubi10"* ]] && return 0
    [[ "$title" == "Update registry.redhat.io/rhel9/rhel-bootc"* ]] && return 0
    [[ "$title" == "Update registry.redhat.io/ubi9"* ]] && return 0
    # Grouped UBI base image updates (renovate.json groupName: "ubi base images")
    [[ "$title" == "chore(deps): update ubi base images"* ]] && return 0
    [[ "$title" == "Update ubi base images"* ]] && return 0
    # Grouped Dockerfile base image updates (renovate.json groupName:
    # "container base images"), used by the console plugin repositories
    # (ubi9 nodejs builder image + ubi9 nginx base image)
    [[ "$title" == "chore(deps): update container base images"* ]] && return 0
    [[ "$title" == "Update container base images"* ]] && return 0
    return 1
}

# True when the title matches any Mintmaker-generated update family.
is_mintmaker_pr() {
    local title="$1"
    is_base_image_update_title "$title" && return 0
    # Konflux bundle references
    [[ "$title" == "chore(deps): update konflux references"* ]] && return 0
    [[ "$title" == "Update Konflux references"* ]] && return 0
    # RPM lockfiles and git submodules
    [[ "$title" == "chore(deps): refresh rpm lockfiles"* ]] && return 0
    [[ "$title" == "Update podvm-payload/kata-containers digest"* ]] && return 0
    [[ "$title" == "chore(deps): update podvm-payload/kata-containers"* ]] && return 0
    [[ "$title" == "Update podvm-payload/guest-components digest"* ]] && return 0
    [[ "$title" == "chore(deps): update podvm-payload/guest-components"* ]] && return 0
    [[ "$title" == "Update config/peerpods/podvm/cloud-api-adaptor digest"* ]] && return 0
    [[ "$title" == "chore(deps): update config/peerpods/podvm/cloud-api-adaptor"* ]] && return 0
    return 1
}
