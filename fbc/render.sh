#!/usr/bin/env sh

# Print what you're doing, exit on error.
set -xe

OCP_VERSIONS=$1

test -n "$OCP_VERSIONS" || OCP_VERSIONS="v*.*"

BUILD_REGISTRY="quay.io/redhat-user-workloads/ose-osc-tenant/"
RELEASE_REGISTRY="registry.redhat.io/openshift-sandboxed-containers/"
PACKAGE_NAME="sandboxed-containers-operator"
TEMPLATE_NAME="catalog-template.yaml"
ICON="icon.png"
ICON_BASE64="$ICON.base64"

# Use BRANCH_BUILD_SUFFIX to add a suffix to the build registry's image
# When we build from a release branch, the resulting builds have a suffix corresponding
# to that branch. The released image is the same, but the render script must know
# what version we're building from in order to find the build image.
# Format: BRANCH_BUILD_SUFFIX="-vX-Y"
# e.g: BRANCH_BUILD_SUFFIX="-v1-12"
BRANCH_BUILD_SUFFIX=${BRANCH_BUILD_SUFFIX:-""}

echo

base64 "$ICON" > "$ICON_BASE64"

for OCP_VERSION in $OCP_VERSIONS
do
    pushd "$OCP_VERSION"

    RELEASE_IMAGE=$(yq '.entries[] | select(.schema == "olm.bundle") | .image' "$TEMPLATE_NAME" | tail -n1)
    BUILD_IMAGE=$(echo "$RELEASE_IMAGE" | sed "s|$RELEASE_REGISTRY|$BUILD_REGISTRY|")
    BUILD_IMAGE=$(echo "$BUILD_IMAGE" | sed "s|@|${BRANCH_BUILD_SUFFIX}@|")

    # Render from a temporary copy of the template, so the original is never
    # left dirty if a later step (e.g. `opm`) fails and the script exits.
    RENDER_TEMPLATE="$PWD/$TEMPLATE_NAME.render.yaml"
    trap 'rm -f "$RENDER_TEMPLATE"' EXIT
    cp "$TEMPLATE_NAME" "$RENDER_TEMPLATE"

    # Switch to the build registry, so `opm` can pull freely.
    sed -i "s|$RELEASE_IMAGE|$BUILD_IMAGE|" "$RENDER_TEMPLATE"

    # Add the icon data.
    yq -i ".entries[0].icon.base64data = \"$(cat ../$ICON_BASE64)\"" "$RENDER_TEMPLATE"

    # test-fbc tracks the newest bundle image, and every release renames the
    # CSV. The Konflux nudge only rewrites the image digest in the template,
    # so derive the channel entry from the bundle itself, replacing the
    # VERSION placeholders. Otherwise `opm serve` rejects the catalog with
    # "bundle ... not found in any channel entries" once the CSV name
    # changes.
    if [ "$OCP_VERSION" = "test-fbc" ]; then
        BUNDLE_NAME=$(opm render "$BUILD_IMAGE" | yq -r 'select(.schema == "olm.bundle") | .name')
        BUNDLE_VERSION=${BUNDLE_NAME##*.v}
        if [ -z "$BUNDLE_NAME" ] || [ "$BUNDLE_VERSION" = "$BUNDLE_NAME" ]; then
            echo "Unable to read the bundle name from $BUILD_IMAGE" >&2
            exit 1
        fi
        sed -i "s|VERSION|$BUNDLE_VERSION|g" "$RENDER_TEMPLATE"
    fi

    # enable migrate params for OCP 4.17 and onwards
    # skip the check for test-fbc, assuming it is always using the latest version
    MIGRATE_PARAM="--migrate-level bundle-object-to-csv-metadata"
    if [ "$OCP_VERSION" != "test-fbc" ]; then
        OCP_VERSION_NUMERAL=$(echo $OCP_VERSION | grep -o -E '[0-9.]+')
        if [ "`echo "${OCP_VERSION_NUMERAL} < 4.17" | bc`" -eq 1 ]; then
            MIGRATE_PARAM=""
        fi
    fi

    # Render that template. It's what we're here for.
    opm $MIGRATE_PARAM alpha render-template basic "$RENDER_TEMPLATE" > catalog/${PACKAGE_NAME}/catalog.json

    # Switch back to the release registry in the rendered catalog.
    sed -i "s|$BUILD_IMAGE|$RELEASE_IMAGE|" catalog/${PACKAGE_NAME}/catalog.json

    rm -f "$RENDER_TEMPLATE"

    popd
    echo
done

# No more debug. All went good.
set +x

echo "
Done."
