FROM registry.access.redhat.com/ubi9/skopeo:9.9-1795227280

ARG ORG_ID
ARG ACTIVATION_KEY
ARG VERSION
ARG CPE_STRING

# This registers RHEL when building on an unsubscribed system
# If you are running a UBI container on a registered and subscribed RHEL host,
# the main RHEL Server repository is enabled inside the standard UBI container.
# Uncomment this and provide the associated ARG variables to register.
#RUN if [ -n "${ACTIVATION_KEY}" ] && [ -n "${ORG_ID}" ]; then \
#    rm -f /etc/rhsm-host && rm -f /etc/pki/entitlement-host; \
#    subscription-manager register --org=${ORG_ID} --activationkey=${ACTIVATION_KEY}; \
#    fi

RUN mkdir -p /scripts

ADD osc-kata-install.sh osc-log-level.sh lib.sh osc-kata-addons-install.sh /scripts/

# Install golang for building umoci, and python3 for release payload
# image-references parsing at runtime
RUN dnf install -y golang python3 && dnf clean all

# Copy go.mod and go.sum to use our dependency versions
COPY go.mod go.sum /tmp/tools/
WORKDIR /tmp/tools

# Build and install umoci using our module's dependency versions
RUN GOSUMDB=off GOBIN=/usr/local/bin go install github.com/opencontainers/umoci/cmd/umoci

# Clean up the tools directory and remove golang to reduce image size
# (python3 is retained for runtime image-references parsing)
RUN cd / && rm -rf /tmp/tools && dnf remove -y golang && dnf clean all

# Red Hat labels
LABEL name="openshift-sandboxed-containers/osc-daemonset-rhel9" \
cpe="$CPE_STRING" \
version="$VERSION" \
com.redhat.component="osc-daemonset" \
summary="This daemonset manages the Openshift Sandboxed Containers runtime installation" \
maintainer="redhat@redhat.com" \
description="The Openshift Sandboxed containers daemonset manages the deployment of node-side components" \
io.k8s.display-name="openshift-sandboxed-containers-operator" \
io.k8s.description="This daemonset manages the Openshift Sandboxed Containers runtime installation" \
io.openshift.tags=""


WORKDIR /

CMD ["/scripts/osc-kata-install.sh"]
