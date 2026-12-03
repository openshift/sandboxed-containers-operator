#!/bin/bash

# Tests for redact_secret_data in must-gather/collection-scripts/
# gather_common: the YAML files produced by oc adm inspect contain
# Secrets with their data (registry credentials, TLS keys, the OLM CA
# key), which makes the leak detection strike the whole must-gather
# archive. Only the values of the data/stringData maps of kind: Secret
# documents may be redacted; everything else — including ConfigMap
# data — must be preserved verbatim.
#
# Run with: bash tests/redact_secret_data_test.sh   (or: make test)

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
temp_dir=$(mktemp -d)
trap 'chmod -R u+rX "$temp_dir" 2>/dev/null; rm -rf "$temp_dir"' EXIT

export BASE_COLLECTION_PATH="$temp_dir/must-gather"
mkdir -p "$BASE_COLLECTION_PATH"

source "$script_dir/collection-scripts/gather_common"

failures=0
ok()  { echo "  ok   - $1"; }
bad() { echo "  FAIL - $1"; failures=$((failures + 1)); }
assert_contains() {  # description haystack needle
    if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1 ('$3' not found)"; fi
}
assert_not_contains() {  # description haystack needle
    if [[ "$2" != *"$3"* ]]; then ok "$1"; else bad "$1 ('$3' found)"; fi
}
assert_identical() {  # description file1 file2
    if cmp -s "$2" "$3"; then ok "$1"; else bad "$1 ($2 and $3 differ)"; fi
}

tree="$temp_dir/inspect"
mkdir -p "$tree/namespaces/openshift-marketplace/core" "$tree/nested/deep"

# Multi-document stream: ConfigMap, Secret (data), Deployment, Secret
# (stringData), Secret (empty data) — only the Secret data values may go.
cat > "$tree/namespaces/openshift-marketplace/core/secrets.yaml" <<'EOF'
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: keep-my-data
data:
  key: diagnostic-value
---
apiVersion: v1
kind: Secret
metadata:
  name: tls-secret
type: kubernetes.io/tls
data:
  tls.crt: LS0tLS1CRUdJTiBDRVJUSUZJQ0FURS0tLS0tCg==
  tls.key: LS0tLS1CRUdJTiBSU0EgUFJJVkFURSBLRVktLS0tLQo=
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: untouched-deploy
spec:
  replicas: 1
---
apiVersion: v1
kind: Secret
metadata:
  name: string-secret
type: Opaque
stringData:
  password: hunter2
---
apiVersion: v1
kind: Secret
metadata:
  name: empty-secret
type: Opaque
data: {}
EOF

# The shape oc adm inspect actually produces: an "items:" list whose
# entries are Secrets, with the fields at the item indent and data:
# before kind: (oc sorts fields alphabetically). A ConfigMap item sits
# in the same list and must keep its data.
cat > "$tree/namespaces/openshift-marketplace/core/secrets-list.yaml" <<'EOF'
---
apiVersion: v1
items:
- apiVersion: v1
  data:
    .dockercfg: LS1ic2RlZmF1bHQtdG9rZW4tLS0K
  kind: Secret
  metadata:
    name: builder-dockercfg-abcde
    ownerReferences:
    - apiVersion: v1
      kind: ServiceAccount
      name: builder
  type: kubernetes.io/dockercfg
- apiVersion: v1
  data:
    tls.crt: LS0tLS1CRUdJTiBDRVJUSUZJQ0FURS0tLS0tCg==
    tls.key: LS0tLS1CRUdJTiBSU0EgUFJJVkFURSBLRVktLS0tLQo=
  kind: Secret
  metadata:
    name: olm-operator-serving-cert
  type: kubernetes.io/tls
- apiVersion: v1
  data:
    entry: config-diagnostic-value
  kind: ConfigMap
  metadata:
    name: list-configmap
kind: SecretList
metadata: {}
EOF

# A file without any Secret must stay byte-identical.
cat > "$tree/nested/deep/configmaps.yaml" <<'EOF'
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: plain
data:
  entry: kept
EOF
cp "$tree/nested/deep/configmaps.yaml" "$temp_dir/configmaps.orig"

# Unreadable Secret file: processing fails (skipped when running as root)
run_permission_tests=0
if [[ $(id -u) -ne 0 ]]; then
    run_permission_tests=1
    cat > "$tree/nested/locked.yaml" <<'EOF'
---
apiVersion: v1
kind: Secret
metadata:
  name: locked
data:
  key: locked-value
EOF
    chmod 000 "$tree/nested/locked.yaml"
fi

rc=0
redact_secret_data "$tree" || rc=$?

secrets=$(cat "$tree/namespaces/openshift-marketplace/core/secrets.yaml")
secret_list=$(cat "$tree/namespaces/openshift-marketplace/core/secrets-list.yaml")

assert_contains "tls.crt value redacted" "$secrets" 'tls.crt: <redacted>'
assert_contains "tls.key value redacted" "$secrets" 'tls.key: <redacted>'
assert_not_contains "tls base64 gone" "$secrets" "LS0tLS1CRUdJTiBDRVJUSUZ"
assert_not_contains "private key base64 gone" "$secrets" "LS0tLS1CRUdJTiBSU0E"
assert_contains "ConfigMap data preserved" "$secrets" "key: diagnostic-value"
assert_contains "Deployment untouched" "$secrets" "name: untouched-deploy"
assert_contains "stringData value redacted" "$secrets" "password: <redacted>"
assert_not_contains "stringData plaintext gone" "$secrets" "hunter2"
assert_contains "empty data map unchanged" "$secrets" "data: {}"
assert_contains "Secret objects kept" "$secrets" "name: tls-secret"

assert_contains "list: dockercfg redacted" "$secret_list" '.dockercfg: <redacted>'
assert_contains "list: tls.key redacted" "$secret_list" 'tls.key: <redacted>'
assert_not_contains "list: secret base64 gone" "$secret_list" "LS0tLS1CRUdJTiBSU0E"
assert_contains "list: Secret items kept" "$secret_list" "name: builder-dockercfg-abcde"
assert_contains "list: ownerReferences kept" "$secret_list" "kind: ServiceAccount"
assert_contains "list: ConfigMap item data preserved" "$secret_list" "entry: config-diagnostic-value"
assert_contains "list: SecretList container kept" "$secret_list" "kind: SecretList"
assert_identical "Secret-free file is byte-identical" "$temp_dir/configmaps.orig" "$tree/nested/deep/configmaps.yaml"

# no temporary files left behind
if find "$tree" -name '*.redacting*' | grep -q .; then
    bad "no .redacting leftovers"
else
    ok "no .redacting leftovers"
fi

if [[ $run_permission_tests -eq 1 ]]; then
    if [[ $rc -ne 0 ]]; then
        ok "unreadable file makes redaction fail"
    else
        bad "unreadable file makes redaction fail (rc=0)"
    fi
    if [[ ! -e "$tree/nested/locked.yaml" ]]; then
        ok "file that cannot be redacted is dropped"
    else
        bad "file that cannot be redacted is dropped (still present)"
    fi
else
    if [[ $rc -ne 0 ]]; then
        bad "redaction should succeed when all files are readable (rc=$rc)"
    else
        ok "redaction succeeds when all files are readable"
    fi
fi

# A missing directory is not an error (nothing was collected)
if redact_secret_data "$temp_dir/does-not-exist"; then
    ok "missing directory is tolerated"
else
    bad "missing directory is tolerated"
fi

echo
if (( failures == 0 )); then
    echo "redact_secret_data tests passed"
    exit 0
fi
echo "redact_secret_data tests FAILED ($failures failure(s))"
exit 1
