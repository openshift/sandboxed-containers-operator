#!/bin/bash
# FILEPATH: aws-podvm-image-handler.sh

# This script is used to create or delete AWS AMI for podvm
# The basic assumption is that the required variables are set as environment variables in the pod
# Typically the variables are read from configmaps and set as environment variables in the pod
# The script will be called with one of the following options:
# Create image (-c)
# Delete image (-C)

# include common functions from lib.sh
# shellcheck source=/dev/null
# The directory is where aws-podvm-image-handler.sh is located
source "$(dirname "$0")"/lib.sh

# Function to verify that the required variables are set

function verify_vars() {
    # Ensure CLOUD_PROVIDER is set to aws
    [[ -z "${CLOUD_PROVIDER}" || "${CLOUD_PROVIDER}" != "aws" ]] && error_exit "CLOUD_PROVIDER is empty or not set to aws"

    # Check for AWS credentials - support both static credentials and IRSA
    if [[ -n "${AWS_ACCESS_KEY_ID}" && -n "${AWS_SECRET_ACCESS_KEY}" ]]; then
        echo "Verified static AWS credentials"
    elif [[ -n "${AWS_ROLE_ARN}" && -n "${AWS_WEB_IDENTITY_TOKEN_FILE}" ]]; then
        echo "Verified AWS IRSA (IAM Roles for Service Accounts) variables"
    else
        error_exit "Neither static credentials (AWS_ACCESS_KEY_ID + AWS_SECRET_ACCESS_KEY) nor IRSA credentials (AWS_ROLE_ARN + AWS_WEB_IDENTITY_TOKEN_FILE) are set"
    fi

    # Packer variables
    [[ -z "${INSTANCE_TYPE}" ]] && error_exit "INSTANCE_TYPE is not set"
    [[ -z "${PODVM_DISTRO}" ]] && error_exit "PODVM_DISTRO is not set"

    # if AWS_REGION is empty, try to get it from the metadata service
    if [[ ! "${AWS_REGION}" ]]; then
        AWS_REGION=$(curl -m 30 -s --show-error http://169.254.169.254/latest/meta-data/placement/region ||
            error_exit "Failed to get AWS_REGION from metadata service")
        export AWS_REGION
    fi
    [[ ! "${AWS_REGION}" ]] && error_exit "AWS_REGION is not set"

    # If AWS_VPC_ID is empty, try to get it from the metadata service
    if [[ ! "${AWS_VPC_ID}" ]]; then
        MAC=$(curl -m 3 -s http://169.254.169.254/latest/meta-data/mac ||
            error_exit "Failed to get MAC from metadata service")

        [[ "${MAC}" ]] && error_exit "MAC is not set"

        AWS_VPC_ID=$(curl -m 30 -s --show-error http://169.254.169.254/latest/meta-data/network/interfaces/macs/"${MAC}"/vpc-id ||
            error_exit "Failed to get AWS_VPC_ID from metadata service")
        export AWS_VPC_ID
    fi
    [[ ! "${AWS_VPC_ID}" ]] && error_exit "AWS_VPC_ID is not set"

    # If AWS_SUBNET_ID is empty, try to get it from the metadata service
    if [[ ! "${AWS_SUBNET_ID}" ]]; then
        MAC=$(curl -m 3 -s http://169.254.169.254/latest/meta-data/mac ||
            error_exit "Failed to get MAC from metadata service")

        [[ "${MAC}" ]] && error_exit "MAC is not set"

        AWS_SUBNET_ID=$(curl -m 30 -s --show-error http://169.254.169.254/latest/meta-data/network/interfaces/macs/"${MAC}"/subnet-id ||
            error_exit "Failed to get AWS_SUBNET_ID from metadata service")
        export AWS_SUBNET_ID
    fi
    [[ ! "${AWS_SUBNET_ID}" ]] && error_exit "AWS_SUBNET_ID is not set"

    [[ -z "${AMI_BASE_NAME}" ]] && error_exit "AMI_BASE_NAME is not set"
    [[ -z "${AMI_VERSION}" ]] && error_exit "AMI_VERSION is not set"
    [[ -z "${AMI_VOLUME_SIZE}" ]] && error_exit "AMI_VOLUME_SIZE is not set"

    [[ -z "${PODVM_DISTRO}" ]] && error_exit "PODVM_DISTRO is not set"
    [[ -z "${DISABLE_CLOUD_CONFIG}" ]] && error_exit "DISABLE_CLOUD_CONFIG is not set"

    [[ -z "${CAA_SRC}" ]] && error_exit "CAA_SRC is empty"
    [[ -z "${CAA_REF}" ]] && error_exit "CAA_REF is empty"

    # Ensure booleans are set
    [[ -z "${INSTALL_PACKAGES}" ]] && error_exit "INSTALL_PACKAGES is empty"
    [[ -z "${DOWNLOAD_SOURCES}" ]] && error_exit "DOWNLOAD_SOURCES is empty"
    [[ -z "${CONFIDENTIAL_COMPUTE_ENABLED}" ]] && error_exit "CONFIDENTIAL_COMPUTE_ENABLED is empty"
    [[ -z "${DISABLE_CLOUD_CONFIG}" ]] && error_exit "DISABLE_CLOUD_CONFIG is empty"
    [[ -z "${ENABLE_NVIDIA_GPU}" ]] && error_exit "ENABLE_NVIDIA_GPU is empty"
}

# function to download and install aws cli

function install_aws_cli() {
    # Install aws cli
    # If any error occurs, exit the script with an error message

    # Check if aws cli is already installed
    if command -v aws &>/dev/null; then
        echo "aws cli is already installed"
        return
    fi

    # Download aws cli v2
    curl "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o "/tmp/awscliv2.zip" ||
        error_exit "Failed to download aws cli"

    # Install aws cli v2
    unzip -q -o "/tmp/awscliv2.zip" -d "/tmp" ||
        error_exit "Failed to unzip aws cli"
    /tmp/aws/install ||
        error_exit "Failed to install aws cli"

    # Clean up temporary files
    rm -f "/tmp/awscliv2.zip"
}

# Function to use packer to create AWS ami

function create_ami_using_packer() {
    echo "Creating AWS AMI using packer"

    # Create AWS image using packer
    # If any error occurs, exit the script with an error message
    # The variables are set before calling the function

    # If PODVM_DISTRO is not set to rhel then exit
    [[ "${PODVM_DISTRO}" != "rhel" ]] && error_exit "unsupported distro"

    # Set the packer variables

    export PKR_VAR_instance_type="${INSTANCE_TYPE}"
    export PKR_VAR_region="${AWS_REGION}"
    export PKR_VAR_vpc_id="${AWS_VPC_ID}"
    export PKR_VAR_subnet_id="${AWS_SUBNET_ID}"
    export PKR_VAR_ami_name="${AMI_NAME}"
    export PKR_VAR_volume_size="${AMI_VOLUME_SIZE}"

    # The makefile in aws/image directory is explicitly using these
    # TBD: fix the makefile
    export IMAGE_NAME="${AMI_NAME}"
    export VOL_SIZE="${AMI_VOLUME_SIZE}"

    cd "${CAA_SRC_DIR}"/aws/image ||
        error_exit "Failed to change directory to ${CAA_SRC_DIR}/aws/image"
    packer init "${PODVM_DISTRO}"/
    make BINARIES= PAUSE_BUNDLE= image

    # Wait for the ami to be created

}

function set_ami_name() {
    # Set the image name
    AMI_NAME="${AMI_BASE_NAME}-${AMI_VERSION}"
    export AMI_NAME
}

# Function to get the ami id of the newly created image

function get_ami_id() {
    echo "Getting the ami id"

    # Get the ami id of the newly created image
    # If any error occurs, exit the script with an error message

    # Get the ami id
    AMI_ID=$(aws ec2 describe-images --region "${AWS_REGION}" --filters "Name=name,Values=${AMI_NAME}" --query 'Images[*].ImageId' --output text) ||
        error_exit "Failed to get the ami id"

    # Set the ami id as an environment variable
    export AMI_ID

    echo "ID of the newly created ami: ${AMI_ID}"

}

# Function to get all the ami ids for the given base name

function get_all_ami_ids() {
    echo "Getting all ami ids"

    # Get all the ami ids for the given base name
    # If any error occurs, exit the script with an error message

    # Get the ami id list
    AMI_ID_LIST=$(aws ec2 describe-images --region "${AWS_REGION}" --filters "Name=name,Values=${AMI_BASE_NAME}-*" --query 'Images[*].ImageId' --output text) ||
        error_exit "Failed to get the ami id list"

    # Set the ami id list as an environment variable
    export AMI_ID_LIST

    # Display the list of amis
    echo "${AMI_ID_LIST}"

}

# Function to convert bootc container image to cloud image
# Input:
# 1. container_image_repo_url: The registry URL of the source container image.
# 2. image_tag: The tag of the source container image.
# 3. auth_json_file (can be empty): Path to the registry secret file to use for downloading the image.
# 4. aws_ami_name: Name for the AMI in AWS
# 5. aws_bucket: Target S3 bucket name for intermediate storage when creating AMI (bucket must exist)
# Output: ami

function bootc_to_ami() {
    container_image_repo_url="${1}"
    image_tag="${2}"
    auth_json_file="${3}"
    aws_ami_name="${4}"
    aws_bucket="${5}" # bucket must exist

    # Validate credentials - support both static and IRSA
    # Note: IRSA check is also done earlier in create_ami_from_prebuilt_artifact() to prevent resource leaks,
    # but kept here for consistency and future use
    if [[ -n "$AWS_ACCESS_KEY_ID" && -n "$AWS_SECRET_ACCESS_KEY" ]]; then
        echo "bootc_to_ami: Using static AWS credentials"
	# TODO: pass as env file
        run_args="--env AWS_ACCESS_KEY_ID --env AWS_SECRET_ACCESS_KEY"
    elif [[ -n "$AWS_ROLE_ARN" && -n "$AWS_WEB_IDENTITY_TOKEN_FILE" ]]; then
        error_exit "bootc_to_ami failed: IRSA are not yet supported by the Bootc Image Builder"
	# see https://github.com/osbuild/bootc-image-builder#aws-credentials-file
    else
        error_exit "bootc_to_ami failed: no valid credentials are properly configured"
    fi

    bib_args="--type ami --aws-ami-name ${aws_ami_name} --aws-bucket ${aws_bucket} --aws-region ${AWS_REGION}"
    bootc_image_builder_conversion "${container_image_repo_url}" "${image_tag}" "${auth_json_file}" "${run_args}" "${bib_args}"
}

# Check if peer-pods-secret is based on CCO-created secret (needs permissions extension) or otherwise (should have full permissions).
# Returns 0 if CCO flow, 1 otherwise (should have full permissions).
function is_cco_flow_secret() {
    local cco_label=$(kubectl get secret peer-pods-secret \
        -n openshift-sandboxed-containers-operator \
        -o jsonpath='{.metadata.labels.kataconfiguration\.openshift\.io/credentials-request-based}' 2>/dev/null)

    if [[ "$cco_label" == "true" ]]; then
        return 0
    else
        return 1
    fi
}

# Returns 0 if the user supplied a custom bucket name. USER_PROVIDED_BUCKET is
# captured in prepare_for_prebuilt_artifact() before the generated default is
# applied.
function is_user_provided_bucket() {
    [[ "${USER_PROVIDED_BUCKET}" == "true" ]]
}

function prepare_for_prebuilt_artifact() {
    echo "Preparing infrastructure for prebuilt artifact"

    # Capture user-provided-ness before the default below overwrites BUCKET_NAME.
    USER_PROVIDED_BUCKET=false
    [[ -n "${BUCKET_NAME}" ]] && USER_PROVIDED_BUCKET=true

    # No custom bucket: derive a per-version default, recomputed each run so it
    # tracks the current AMI_VERSION and stays symmetric with cleanup.
    if [[ "${USER_PROVIDED_BUCKET}" == "false" ]]; then
        export BUCKET_NAME=${AMI_BASE_NAME}-${AMI_VERSION}

        # Record the generated name for visibility only; never read back.
        kubectl patch configmap aws-podvm-image-cm -n openshift-sandboxed-containers-operator --type merge -p "{\"data\":{\"GENERATED_BUCKET_NAME\":\"${BUCKET_NAME}\"}}"
    fi

    # Determine credential source and handle appropriately
    local extended_secret_name="peer-pods-image-creation-secret"

    if [[ -n "${AWS_ROLE_ARN}" && -n "${AWS_WEB_IDENTITY_TOKEN_FILE}" ]]; then
        echo "Using IRSA credentials for image creation"
        /scripts/ami-helper.sh -s -b ${BUCKET_NAME} || error_exit "Failed to create bucket using the helper script"
    elif is_cco_flow_secret; then
        echo "CCO flow detected, requesting credential extension"
        /scripts/ami-helper.sh -i -b ${BUCKET_NAME} || error_exit "Failed to extend credentials using the helper script"
        export AWS_ACCESS_KEY_ID=$(kubectl get secret ${extended_secret_name} -n openshift-sandboxed-containers-operator -o jsonpath='{.data.aws_access_key_id}' | base64 -d)
        export AWS_SECRET_ACCESS_KEY=$(kubectl get secret ${extended_secret_name} -n openshift-sandboxed-containers-operator -o jsonpath='{.data.aws_secret_access_key}' | base64 -d)
    elif is_user_provided_bucket; then
        # A custom bucket name was supplied: assume the user manages the bucket
        # and vmimport role themselves (e.g. with narrowly-scoped credentials).
        # Validate the bucket exists rather than creating it.
        echo "Using manual credentials with a user-provided bucket (expecting s3 ${BUCKET_NAME} bucket and vmimport role to exist)"
        aws s3api head-bucket --bucket ${BUCKET_NAME} --region ${AWS_REGION} 2>/dev/null || \
            error_exit "Bucket ${BUCKET_NAME} not found or not accessible. When providing a custom bucket name you must create the bucket and vmimport role before image creation. See docs/credentials-handling.md for details."
        echo "Verified bucket ${BUCKET_NAME} is accessible"
    else
        # No custom bucket name: assume the provided credentials have full
        # permissions and create the bucket and vmimport role, same as IRSA.
        echo "Using manual credentials: creating bucket and vmimport role"
        /scripts/ami-helper.sh -s -b ${BUCKET_NAME} || error_exit "Failed to create bucket using the helper script"
        echo "Note: the provided credentials need S3 and iam:CreateRole/PassRole permissions. It is recommended to reduce these permissions after image creation."
    fi
}

function create_ami_from_prebuilt_artifact() {
    echo "Creating AWS AMI image from prebuilt artifact"

    # Get the PODVM_IMAGE_TYPE, PODVM_IMAGE_TAG and PODVM_IMAGE_SRC_PATH early
    get_image_type_url_and_path

    # Reject IRSA for bootc image type before creating any resources
    # see https://github.com/osbuild/bootc-image-builder#aws-credentials-file
    if [[ "${PODVM_IMAGE_TYPE}" == "bootc" && -n "${AWS_ROLE_ARN}" && -n "${AWS_WEB_IDENTITY_TOKEN_FILE}" ]]; then
        error_exit "bootc image type with IRSA credentials is not yet supported by the Bootc Image Builder"
    fi

    prepare_for_prebuilt_artifact

    echo "Pulling the podvm image from the provided path"
    image_src="/tmp/image"
    extraction_destination_path="/image"
    image_repo_auth_file="/tmp/regauth/auth.json"

    [[ ! ${BUCKET_NAME} ]] && error_exit "BUCKET_NAME is not defined"

    case "${PODVM_IMAGE_TYPE}" in
    oci)
        echo "Extracting the raw image from the given path."

        mkdir -p "${extraction_destination_path}" ||
            error_exit "Failed to create the image directory"

        extract_container_image "${PODVM_IMAGE_URL}" \
            "${PODVM_IMAGE_TAG}" \
            "${image_src}" \
            "${extraction_destination_path}" \
            "${image_repo_auth_file}"

        # Form the path of the podvm disk image.
        podvm_image_path="${extraction_destination_path}/rootfs/${PODVM_IMAGE_SRC_PATH}"

        upload_image_to_s3

        import_snapshot_n_wait

        register_ami
        ;;
    bootc)
        echo "Converting the bootc image to AMI"

        bootc_to_ami "${PODVM_IMAGE_URL}" "${PODVM_IMAGE_TAG}" "${image_repo_auth_file}" "${AMI_NAME}" "${BUCKET_NAME}"
        ;;
    *)
        error_exit "Currently only OCI image unpacking is supported, exiting."
        ;;
    esac

}

# Delete the intermediate S3 bucket and, for the CCO flow, the extended
# image-creation credentials. Must run AFTER get_ami_id: in the CCO flow the
# cleanup deletes the CredentialsRequest, which revokes the exported access keys
# that get_ami_id still relies on.
function cleanup_prebuilt_intermediate_resources() {
    # Cleanup: delete bucket and credentials based on credential source
    if [[ -n "${AWS_ROLE_ARN}" ]]; then
        echo "IRSA flow: deleting bucket and this build's vmimport inline policy (shared vmimport role is kept; no credential cleanup needed)"
        /scripts/ami-helper.sh -s -d -b ${BUCKET_NAME} || echo "Warning: Failed to delete bucket"
    elif is_cco_flow_secret; then
        echo "CCO flow: deleting bucket and cleaning extended credentials"
        /scripts/ami-helper.sh -i -c -d -b ${BUCKET_NAME} || echo "Warning: Failed to clean up"
    elif is_user_provided_bucket; then
        echo "Manual credentials with user-provided bucket: skipping cleanup (bucket and vmimport role are user-managed)"
    else
        echo "Manual credentials: deleting bucket and this build's vmimport inline policy (shared vmimport role is kept)"
        /scripts/ami-helper.sh -s -d -b ${BUCKET_NAME} || echo "Warning: Failed to delete the bucket. Make sure to re-enable any permissions that were previously reduced"
    fi
}

function upload_image_to_s3() {
    echo "Uploading the image to S3"

    # Check if the image exists
    [[ ! -f "${podvm_image_path}" ]] && error_exit "Image does not exist at ${podvm_image_path}"

    get_podvm_image_format ${podvm_image_path}

    if [[ "${PODVM_IMAGE_FORMAT}" == "qcow2" ]]; then
        convert_qcow2_to_raw ${podvm_image_path}
        raw_to_upload=${RAW_IMAGE_PATH}
    elif [[ "${PODVM_IMAGE_FORMAT}" == "raw" ]]; then
        raw_to_upload=${podvm_image_path}
    else
        error_exit "Unsupported format"
    fi

    FILENAME="$(basename -- ${raw_to_upload})"
    # Upload the image to S3
    aws s3 cp "${raw_to_upload}" "s3://${BUCKET_NAME}" --region ${AWS_REGION} ||
        error_exit "Failed to upload the image to S3"

    echo "Image uploaded to S3 successfully"
}

import_snapshot_n_wait() {
    echo "Importing image file into snapshot"

    local image_import_json_file=$(mktemp)
    cat <<EOF > "${image_import_json_file}"
{
    "Description": "Peer Pod VM image",
    "Format": "RAW",
    "UserBucket": {
        "S3Bucket": "${BUCKET_NAME}",
        "S3Key": "${FILENAME}"
    }
}
EOF

    local import_task_id=$(aws ec2 import-snapshot --disk-container "file://${image_import_json_file}" --output json --region ${AWS_REGION} | jq -r '.ImportTaskId')

    local import_status=$(aws ec2 describe-import-snapshot-tasks --import-task-ids ${import_task_id} --output json --region ${AWS_REGION} | jq -r '.ImportSnapshotTasks[].SnapshotTaskDetail.Status')
    local x=0
    while [ "${import_status}" = "active" ] && [ $x -lt 120 ]; do
        import_status=$(aws ec2 describe-import-snapshot-tasks --import-task-ids ${import_task_id} --output json --region ${AWS_REGION} | jq -r '.ImportSnapshotTasks[].SnapshotTaskDetail.Status')
        import_status_msg=$(aws ec2 describe-import-snapshot-tasks --import-task-ids ${import_task_id} --output json --region ${AWS_REGION} | jq -r '.ImportSnapshotTasks[].SnapshotTaskDetail.StatusMessage')
        echo "Import Status: ${import_status} / ${import_status_msg}"
        x=$(($x + 1))
        sleep 15
    done
    if [ $x -eq 120 ]; then
        echo "ERROR: Import task taking too long, exiting..."
        exit 1
    elif [ "${import_status}" = "completed" ]; then
        echo "Import completed Successfully"
    else
        echo "Import Failed, exiting"
        exit 2
    fi

    export SNAPSHOT_ID=$(aws ec2 describe-import-snapshot-tasks --import-task-ids ${import_task_id} --output json --region ${AWS_REGION} | jq -r '.ImportSnapshotTasks[].SnapshotTaskDetail.SnapshotId')

    aws ec2 wait snapshot-completed --snapshot-ids ${SNAPSHOT_ID} --region ${AWS_REGION} || exit $?
}


register_ami() {
    echo "Registering AMI with Snapshot $SNAPSHOT_ID"
    local register_json_file=$(mktemp)
    cat <<EOF > "${register_json_file}"
{
    "Architecture": "x86_64",
    "BlockDeviceMappings": [
        {
            "DeviceName": "/dev/xvda",
            "Ebs": {
                "DeleteOnTermination": true,
                "SnapshotId": "${SNAPSHOT_ID}"
            }
        }
    ],
    "Description": "Peer-pod image",
    "RootDeviceName": "/dev/xvda",
    "VirtualizationType": "hvm",
    "EnaSupport": true,
    "BootMode": "uefi"
}
EOF
    AMI_ID=$(aws ec2 register-image --name ${AMI_NAME} --cli-input-json="file://${register_json_file}" --tpm-support v2.0 --output json --region ${AWS_REGION} | jq -r '.ImageId')
    echo "AMI name: ${AMI_NAME}"
    echo "AMI ID: ${AMI_ID}"
}

function create_ami_from_scratch() {
    echo "Creating AWS AMI from scratch"

    # Create the AWS image
    # If any error occurs, exit the script with an error message

    if [[ "${DOWNLOAD_SOURCES}" == "yes" ]]; then
        # Download source code from GitHub
        download_source_code
    fi

    # Prepare the source code for building the ami
    prepare_source_code

    # Prepare the pause image for embedding into the ami
    download_and_extract_pause_image "${PAUSE_IMAGE_REPO}" "${PAUSE_IMAGE_VERSION}" "${CLUSTER_PULL_SECRET_AUTH_FILE}"

    # Create AWS ami using packer
    create_ami_using_packer
}

# Function to create the ami in AWS

function create_ami() {
    echo "Creating AWS AMI"

    # generate & set the ami name
    set_ami_name

    ami_exists
    ami_status=$?

    if [[ "${ami_status}" -eq 0 ]]; then
        echo "AMI exists. Skipping creation"
        return
    elif [[ "${ami_status}" -eq 2 ]]; then
        echo "De-registering AMI (${AMI_NAME}) and deleting associated snapshot, before recreating"
        delete_ami_using_name
    fi

    echo "AMI does not exist. Proceeding to create the AMI"

    # Create the AWS image
    # If any error occurs, exit the script with an error message

    # Install packages if INSTALL_PACKAGES is set to yes
    if [[ "${INSTALL_PACKAGES}" == "yes" ]]; then
        # Install required rpm packages
        install_rpm_packages

        # Install required binary packages
        install_binary_packages
    fi

    if [[ "${IMAGE_TYPE}" == "operator-built" ]]; then
        create_ami_from_scratch
    elif [[ "${IMAGE_TYPE}" == "pre-built" ]]; then
        create_ami_from_prebuilt_artifact
        # The intermediate resources aren't needed anymore.
        # This fires after get_ami_id, which depends on the credentials cleanup revokes.
        trap cleanup_prebuilt_intermediate_resources EXIT
    fi

    # Get the ami id
    # This will set the AMI_ID environment variable
    get_ami_id

    # Add the ami id as annotation to peer-pods-cm configmap
    update_cm_annotation "LATEST_AMI_ID" "${AMI_ID}"
}

# Function to delete the ami's snapshots
# SNAPSHOT_IDS must be set as an environment variable

function delete_ami_snapshots() {
    echo "Deleting AWS AMIs snapshots"

    # SNAPSHOT_IDS shouldn't be empty
    [[ -z "${SNAPSHOT_IDS}" ]] && error_exit "SNAPSHOT_IDS is empty"

    SNAPSHOT_IDS_LIST=($SNAPSHOT_IDS)
    for SNAPSHOT_ID in "${SNAPSHOT_IDS_LIST[@]}"; do

        # Delete the associated snapshot
        aws ec2 delete-snapshot --region "${AWS_REGION}" --snapshot-id "${SNAPSHOT_ID}" ||
            error_exit "Failed to delete snapshot '${SNAPSHOT_ID}'"

        # Validate the snapshot was deleted
        snapshot_description=$(
            aws ec2 describe-snapshots \
                --region "${AWS_REGION}" \
                --filters "Name=snapshot-id,Values='${SNAPSHOT_ID}'" \
                --query "Snapshots" \
                --output text
        ) || error_exit "Failed to get the ami's snapshot description"
        if [[ -n "$snapshot_description" ]]; then
            error_exit "Snapshot '${SNAPSHOT_ID}' still exists after deletion attempt"
        else
            echo "Snapshot '${SNAPSHOT_ID}' successfully deleted"
        fi
    done
}

# Function to delete the ami
# AMI_ID must be set as an environment variable

function delete_ami_using_id() {
    echo "Deleting AWS AMI"

    # Delete the AMI
    # If any error occurs, exit the script with an error message

    # AMI_ID shouldn't be empty
    [[ -z "${AMI_ID}" ]] && error_exit "AMI_ID is empty"

    # Retrieve the associated snapshots before deleting the ami
    SNAPSHOT_IDS_JSON_PATH='Images[].BlockDeviceMappings[].Ebs.SnapshotId'
    SNAPSHOT_IDS=$(
        aws ec2 describe-images \
            --region "${AWS_REGION}" \
            --image-ids "${AMI_ID}" \
            --query "${SNAPSHOT_IDS_JSON_PATH}" \
            --output text
    ) || error_exit "Failed to get the ami's snapshot ids"
    export SNAPSHOT_IDS

    # Delete the ami
    aws ec2 deregister-image --region "${AWS_REGION}" --image-id "${AMI_ID}" ||
        error_exit "Failed to delete the ami"

    # Delete the amis snapshots
    delete_ami_snapshots

    # Remove the ami id annotation from peer-pods-cm configmap
    delete_cm_annotation "LATEST_AMI_ID"

}

# Function to delete AMI and associated snapshots by name
# AMI_NAME must be set as an environment variable

function delete_ami_using_name() {
    echo "Deleting AWS AMI by name"

    # Delete the AMI by name
    # If any error occurs, exit the script with an error message

    # AMI_NAME shouldn't be empty
    [[ -z "${AMI_NAME}" ]] && error_exit "AMI_NAME is empty"

    # Retrieve the AMI ID before deleting the ami
    AMI_ID=$(
        aws ec2 describe-images \
            --region "${AWS_REGION}" \
            --filters "Name=name,Values=${AMI_NAME}" \
            --query 'Images[*].ImageId' \
            --output text
    ) || error_exit "Failed to get the ami id"

    # If AMI_ID is empty, then nothing to do. Return
    [[ -z "${AMI_ID}" ]] && return

    delete_ami_using_id

}

# Check if AMI name exists
# This checks if AMI already exist in Aws
# and the LATEST_AMI_ID annotation is set in the peer-pods-cm configmap
# 0: AMI exists and matches
# 1: AMI does not exist
# 2: AMI mismatch (caller should delete AMI & snapshot)
# The required variables are assumed to be set
function ami_exists() {
    echo "Checking if AMI exists"

    local ami_id latest_ami_id ami_return_code

    # Retrieve the AMI ID from AWS
    ami_id=$(aws ec2 describe-images --region "${AWS_REGION}" --filters "Name=name,Values=${AMI_NAME}" --query 'Images[*].ImageId' --output text)
    ami_return_code=$?

    # Retrieve the latest AMI ID from the configmap
    latest_ami_id=$(kubectl get configmap peer-pods-cm -n openshift-sandboxed-containers-operator -o jsonpath='{.metadata.annotations.LATEST_AMI_ID}')

    # Handle AWS command failure
    if [[ "${ami_return_code}" -ne 0 ]]; then
        error_exit "Error querying AWS for AMI."
    fi

    # Case 1: AMI exists and matches the configmap.
    # In AWS ami_id will be empty if AMI doesn't exist. Unlike Azure which returns an error
    # So we need to additionally check that ami_id is not empty
    if [[ -n "${ami_id}" && -n "${latest_ami_id}" && "${ami_id}" == "${latest_ami_id}" ]]; then
        echo "AMI (${ami_id}) is up-to-date in AWS and configmap."
        return 0
    # Case 2: No AMI in AWS and no record in the configmap
    elif [[ -z "${ami_id}" && -z "${latest_ami_id}" ]]; then
        echo "No AMI found in AWS, and no record in configmap."
        return 1
    # Case 3: AMI missing in AWS but present in configmap
    elif [[ -z "${ami_id}" && -n "${latest_ami_id}" ]]; then
        echo "No AMI found in AWS, but configmap has record (${latest_ami_id}). AMI might have been deleted."
        return 1
    # Case 4: AMI exists in AWS but does not match configmap.
    else
        echo "AMI ID mismatch: AWS AMI (${ami_id}) differs from ConfigMap AMI (${latest_ami_id})."
        return 2 # Caller should delete AMI and snapshot and recreate AMI
    fi

}

# display help message

function display_help() {
    echo "This script is used to create AWS ami for podvm"
    echo "Usage: $0 [-c|-C] [-- install_binaries|install_rpms|install_cli]"
    echo "Options:"
    echo "-c  Create image"
    echo "-C  Delete image"
    echo "-R Recreate podvm-images configMap"
}

# main function

if [ "$#" -eq 0 ]; then
    display_help
    exit 1
fi

if [ "$1" = "--" ]; then
    shift
    # Handle positional parameters
    case "$1" in

    install_binaries)
        install_binary_packages
        ;;
    install_rpms)
        install_rpm_packages
        ;;
    install_cli)
        install_aws_cli
        ;;
    *)
        echo "Unknown argument: $1"
        exit 1
        ;;
    esac
else
    while getopts "cCh" opt; do
        verify_vars
        case ${opt} in
        c)
            # Create the ami
            create_ami
            ;;
        C)
            # Delete the ami
            delete_ami_using_id

            ;;
        h)
            # Display help
            display_help
            exit 0
            ;;
        *)
            # Invalid option
            display_help
            exit 1
            ;;
        esac
    done
fi
