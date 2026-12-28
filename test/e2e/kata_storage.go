package kata

import (
	"context"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/onsi/ginkgo/v2"
	"k8s.io/apimachinery/pkg/util/wait"
)

const (
	accessModeRWO        = "ReadWriteOnce"
	volumeModeFilesystem = "Filesystem"
	defaultPVCSize       = "2Gi"

	// execRetryTimeout bounds retries of oc exec failures that clear on their own.
	execRetryTimeout = 15 * time.Second

	defaultStorageClassJSONPath = `-o=jsonpath={.items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")].metadata.name}`
	sccSupplementalGroupsPath   = `-o=jsonpath={.metadata.annotations.openshift\.io/sa\.scc\.supplemental-groups}`
)

// fallbackRWOStorageClass maps a platform to the CSI StorageClass OpenShift
// presets for it. It applies only when the cluster has no default class.
var fallbackRWOStorageClass = map[string]string{
	"aws":     "gp3-csi",
	"azure":   "managed-csi",
	"gcp":     "standard-csi",
	"vsphere": "thin-csi",
}

// transientExecErrors are oc exec failures that clear on retry: the container
// is still starting, or the API server lost its connection to the kubelet.
var transientExecErrors = []string{
	"container not found",
	"error dialing backend",
	"unable to upgrade connection",
}

// PVCDescription describes a PersistentVolumeClaim. It renders a standalone
// claim through kataPVCTemplate.go.tmpl and also provides the claim spec of a
// generic ephemeral volume (VolumeConfig.claim).
type PVCDescription struct {
	name      string
	baseName  string
	namespace string
	// storageClass left empty omits storageClassName, so the cluster default applies.
	storageClass string
	accessMode   string // ReadWriteOnce, ReadWriteMany, ReadOnlyMany, ReadWriteOncePod
	volumeMode   string // Filesystem or Block
	size         string // Kubernetes quantity, e.g. "2Gi"
}

// NewPVCDescription returns an RWO Filesystem claim of defaultPVCSize on the
// cluster default StorageClass.
func NewPVCDescription(baseName string) *PVCDescription {
	return &PVCDescription{
		baseName:   baseName,
		accessMode: accessModeRWO,
		volumeMode: volumeModeFilesystem,
		size:       defaultPVCSize,
	}
}

// processPVCGoTemplate renders pvc to a temporary manifest and returns its path.
func processPVCGoTemplate(pvc *PVCDescription) (string, error) {
	configFile := setConfigFilePath(getRandomString()+"PVC.yaml", pvc.namespace)
	attributes := map[string]interface{}{
		"name":         pvc.name,
		"storageClass": pvc.storageClass,
		"accessMode":   pvc.accessMode,
		"volumeMode":   pvc.volumeMode,
		"size":         pvc.size,
	}
	if err := createConfigFileFromTemplate(attributes, getTemplatePath("kataPVCTemplate.go.tmpl"), configFile); err != nil {
		return "", fmt.Errorf("failed to process PVC template: %w", err)
	}
	return configFile, nil
}

// createPVCFromDescription creates the claim and returns without waiting for
// Bound: the OpenShift preset classes use WaitForFirstConsumer, so the claim
// stays Pending until a pod mounts it.
func createPVCFromDescription(oc *CLI, pvc *PVCDescription) error {
	if pvc.namespace == "" {
		pvc.namespace = oc.Namespace()
	}
	if pvc.name == "" {
		pvc.name = getRandomString() + "-" + pvc.baseName
	}

	configFile, err := processPVCGoTemplate(pvc)
	if err != nil {
		return err
	}

	ginkgo.By(fmt.Sprintf("Applying PVC %v (class %q, %v, %v, %v)",
		pvc.name, pvc.storageClass, pvc.accessMode, pvc.volumeMode, pvc.size))
	if _, err := oc.AsAdmin().WithoutNamespace().Run("apply").Args("-f", configFile, "-n", pvc.namespace).Output(); err != nil {
		return fmt.Errorf("could not apply PVC %v: %w", configFile, err)
	}
	return nil
}

// getPVName returns the PersistentVolume bound to the claim.
func getPVName(oc *CLI, ns, pvcName string) (string, error) {
	pv, err := oc.AsAdmin().WithoutNamespace().Run("get").Args(
		"pvc", pvcName, "-n", ns, "-o=jsonpath={.spec.volumeName}",
	).Output()
	if err != nil {
		return "", fmt.Errorf("get PV of claim %v: %w", pvcName, err)
	}
	if pv == "" {
		return "", fmt.Errorf("claim %v is not bound to a PV", pvcName)
	}
	return pv, nil
}

// rwoStorageClass picks the StorageClass for an RWO Filesystem claim: the
// cluster default first, so clusters with LVMS or ODF need no platform entry,
// then the platform preset. It returns "" when the cluster has neither.
func rwoStorageClass(oc *CLI, platform string) (string, error) {
	out, err := oc.AsAdmin().WithoutNamespace().Run("get").Args("storageclass", defaultStorageClassJSONPath).Output()
	if err != nil {
		return "", fmt.Errorf("list default StorageClass: %w", err)
	}
	if defaults := strings.Fields(out); len(defaults) > 0 {
		if len(defaults) > 1 {
			Logf("Multiple default StorageClasses %v, using %v", defaults, defaults[0])
		}
		return defaults[0], nil
	}

	preset, ok := fallbackRWOStorageClass[platform]
	if !ok {
		return "", nil
	}
	out, err = oc.AsAdmin().WithoutNamespace().Run("get").Args("storageclass", preset, "--ignore-not-found", "-o=name").Output()
	if err != nil {
		return "", fmt.Errorf("get StorageClass %v: %w", preset, err)
	}
	if out == "" {
		return "", nil
	}
	return preset, nil
}

// namespaceFSGroup returns the first group of the namespace SCC
// supplemental-groups range. restricted-v2 admits only an fsGroup from that
// range and anyuid admits any value, so the result is valid under either SCC.
// Setting it explicitly matters for pods created as admin: SCC admission may
// pick anyuid, which assigns no fsGroup, and a non-root container then cannot
// write to a freshly provisioned volume.
func namespaceFSGroup(oc *CLI, ns string) (int64, error) {
	var value string
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	err := wait.PollUntilContextTimeout(ctx, 2*time.Second, 30*time.Second, true, func(ctx context.Context) (bool, error) {
		out, err := oc.AsAdmin().WithoutNamespace().Run("get").Args("namespace", ns, sccSupplementalGroupsPath).OutputContext(ctx)
		if err != nil {
			Logf("get namespace %v: %v", ns, err)
			return false, nil
		}
		value = out
		return value != "", nil
	})
	if err != nil {
		return 0, fmt.Errorf("namespace %v has no openshift.io/sa.scc.supplemental-groups annotation: %w", ns, err)
	}
	return parseSCCRangeStart(value)
}

// parseSCCRangeStart returns the first ID of an OpenShift SCC range
// annotation. The value holds comma-separated blocks written as
// "<start>/<size>" or "<start>-<end>".
func parseSCCRangeStart(value string) (int64, error) {
	block, _, _ := strings.Cut(value, ",")
	start, _, _ := strings.Cut(block, "/")
	start, _, _ = strings.Cut(start, "-")
	id, err := strconv.ParseInt(strings.TrimSpace(start), 10, 64)
	if err != nil {
		return 0, fmt.Errorf("parse SCC range %q: %w", value, err)
	}
	return id, nil
}

// execInKataPod runs script with /bin/sh -c in the pod's first container and
// returns its stdout. Failures listed in transientExecErrors are retried for
// up to execRetryTimeout; any other failure returns at once.
func execInKataPod(oc *CLI, ns, pod, script string) (string, error) {
	var out string
	var execErr error
	ctx, cancel := context.WithTimeout(context.Background(), execRetryTimeout)
	defer cancel()
	pollErr := wait.PollUntilContextTimeout(ctx, 3*time.Second, execRetryTimeout, true, func(ctx context.Context) (bool, error) {
		out, execErr = oc.AsAdmin().WithoutNamespace().Run("exec").Args(
			pod, "-n", ns, "--", "/bin/sh", "-c", script,
		).OutputContext(ctx)
		if execErr == nil {
			return true, nil
		}
		for _, transient := range transientExecErrors {
			if strings.Contains(execErr.Error(), transient) {
				return false, nil
			}
		}
		return false, execErr
	})
	if pollErr != nil {
		if execErr != nil {
			return out, execErr
		}
		return out, pollErr
	}
	return out, nil
}

// guestMountFSType returns the filesystem type the kata guest reports in
// /proc/mounts for the mount at path. The last matching line wins, since it
// is the mount on top.
func guestMountFSType(oc *CLI, ns, pod, path string) (string, error) {
	return execInKataPod(oc, ns, pod, fmt.Sprintf(`awk -v m=%q '$2 == m {t = $3} END {print t}' /proc/mounts`, path))
}

// checkVolumeReadWrite writes a unique line to dir/testfile, flushes it to the
// backing store with sync -f, and reads it back. It returns the line so a
// later step can verify the data outlived the pod.
func checkVolumeReadWrite(oc *CLI, ns, pod, dir string) (string, error) {
	token := "kata-csi-" + getRandomString()
	file := dir + "/testfile"
	if _, err := execInKataPod(oc, ns, pod, fmt.Sprintf("echo %s > %s && sync -f %s", token, file, file)); err != nil {
		return "", fmt.Errorf("write %v: %w", file, err)
	}
	got, err := execInKataPod(oc, ns, pod, "cat "+file)
	if err != nil {
		return "", fmt.Errorf("read %v: %w", file, err)
	}
	if got != token {
		return "", fmt.Errorf("read %q from %v, wrote %q", got, file, token)
	}
	return token, nil
}

// checkVolumeExec writes a shell script to dir and runs it, proving the
// volume is not mounted noexec in the guest.
func checkVolumeExec(oc *CLI, ns, pod, dir string) error {
	script := dir + "/hello.sh"
	out, err := execInKataPod(oc, ns, pod,
		fmt.Sprintf(`printf '#!/bin/sh\necho kata-exec\n' > %s && chmod +x %s && %s`, script, script, script))
	if err != nil {
		return fmt.Errorf("run %v: %w", script, err)
	}
	if out != "kata-exec" {
		return fmt.Errorf("%v printed %q, want %q", script, out, "kata-exec")
	}
	return nil
}

// checkPVMountedOnNode verifies the kubelet mounted the PV on the node. With
// kata the CSI mount stays on the host and the guest reaches it over virtio-fs.
func checkPVMountedOnNode(oc *CLI, node, pv string) error {
	out, err := DebugNodeWithOptionsAndChroot(oc, node, []string{"-q"}, "/bin/sh", "-c", "mount | grep -F -- "+pv)
	if err != nil {
		return fmt.Errorf("PV %v is not mounted on node %v: %w", pv, node, err)
	}
	Logf("PV %v host mounts on %v:\n%v", pv, node, out)
	return nil
}
