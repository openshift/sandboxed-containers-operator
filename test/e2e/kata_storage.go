package kata

import (
	"context"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/onsi/ginkgo/v2"
	"github.com/onsi/gomega"
	"k8s.io/apimachinery/pkg/util/wait"
)

const (
	accessModeRWO        = "ReadWriteOnce"
	volumeModeFilesystem = "Filesystem"
	volumeModeBlock      = "Block"
	defaultPVCSize       = "2Gi"

	fsGroupChangeOnRootMismatch = "OnRootMismatch"

	// csiVolumeName, csiMountPath and csiDevicePath are the pod volume layout
	// the CSI specs share: a mount for Filesystem claims, a device for Block.
	csiVolumeName = "data"
	csiMountPath  = "/mnt/storage"
	csiDevicePath = "/dev/xvdk"

	// volumeTestFile and volumeTestScript are the files the I/O helpers
	// create under a volume directory.
	volumeTestFile   = "testfile"
	volumeTestScript = "hello.sh"

	// execRetryTimeout bounds retries of oc exec failures that clear on their own.
	execRetryTimeout = 15 * time.Second
	// volumeDetachTimeout bounds the wait for the attach/detach controller to
	// release a volume after its last pod is gone.
	volumeDetachTimeout = 5 * time.Minute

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

// createPVCWithCleanup creates the claim, fails the spec on error, and deletes
// the claim when the spec ends. Call it before creating the pods that use the
// claim: DeferCleanup runs last-in first-out, so the pods go first and the
// claim is not held in Terminating by its own consumers.
func createPVCWithCleanup(oc *CLI, pvc *PVCDescription) {
	ginkgo.DeferCleanup(func() {
		if pvc.name != "" {
			deleteKataResource(oc, "pvc", pvc.namespace, pvc.name)
		}
	})
	err := createPVCFromDescription(oc, pvc)
	gomega.ExpectWithOffset(1, err).NotTo(gomega.HaveOccurred(), "failed to create PVC %v", pvc.baseName)
}

// csiSpecSetup skips the spec where the kata CSI specs do not apply and
// returns the StorageClass and fsGroup they all use. CoCo is out of scope,
// and peer pods attach volumes to the pod VM through a different path.
func csiSpecSetup(oc *CLI, testrun *TestRunDescription, platform string) (string, int64) {
	if testrun.workloadToTest == "coco" {
		ginkgo.Skip("Test not supported with coco")
	}
	if testrun.enablePeerPods {
		ginkgo.Skip("Peer-pods attach CSI volumes through a different path")
	}

	storageClass, err := rwoStorageClass(oc, platform)
	gomega.ExpectWithOffset(1, err).NotTo(gomega.HaveOccurred(), "failed to select a StorageClass")
	if storageClass == "" {
		ginkgo.Skip(fmt.Sprintf("no default or preset CSI StorageClass on platform %q", platform))
	}

	fsGroup, err := namespaceFSGroup(oc, oc.Namespace())
	gomega.ExpectWithOffset(1, err).NotTo(gomega.HaveOccurred(), "failed to read the namespace fsGroup range")
	return storageClass, fsGroup
}

// newPVCPod returns a kata pod that mounts claim at csiMountPath with fsGroup
// set, the layout every CSI spec starts from.
func newPVCPod(testrun *TestRunDescription, baseName, claim string, fsGroup int64) *PodDescription {
	pod := NewPodDescription(testrun, baseName)
	pod.fsGroup = &fsGroup
	pod.volumes = []VolumeConfig{{
		name:       csiVolumeName,
		volumeType: volumeTypePVC,
		claimName:  claim,
		mountPath:  csiMountPath,
	}}
	return pod
}

// ephemeralClaimName returns the name Kubernetes gives the claim of a generic
// ephemeral volume.
func ephemeralClaimName(pod, volume string) string {
	return pod + "-" + volume
}

// boundPVName waits for the claim to reach Bound and returns its PV. Call it
// after a pod uses the claim: the preset classes bind on first consumer.
func boundPVName(oc *CLI, ns, pvcName string) (string, error) {
	if _, err := checkResourceJsonpath(oc, "pvc", pvcName, ns,
		"-o=jsonpath={.status.phase}", "Bound", resSnoose*time.Second, 10*time.Second); err != nil {
		return "", err
	}
	return getPVName(oc, ns, pvcName)
}

// waitVolumeDetached waits until no VolumeAttachment references pv, so the
// next pod on the claim gets a fresh attach to a fresh VM.
func waitVolumeDetached(oc *CLI, pv string) error {
	jsonpath := fmt.Sprintf(`-o=jsonpath={.items[?(@.spec.source.persistentVolumeName=="%s")].metadata.name}`, pv)
	ctx, cancel := context.WithTimeout(context.Background(), volumeDetachTimeout)
	defer cancel()
	err := wait.PollUntilContextTimeout(ctx, 10*time.Second, volumeDetachTimeout, true, func(ctx context.Context) (bool, error) {
		out, err := oc.AsAdmin().WithoutNamespace().Run("get").Args("volumeattachments", jsonpath).OutputContext(ctx)
		if err != nil {
			Logf("list VolumeAttachments: %v", err)
			return false, nil
		}
		if out != "" {
			Logf("Waiting for PV %v to detach (VolumeAttachment %v)", pv, out)
			return false, nil
		}
		return true, nil
	})
	if err != nil {
		return fmt.Errorf("PV %v still attached after %v: %w", pv, volumeDetachTimeout, err)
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

// volumeWrite writes a unique line to dir/testfile and flushes it to the
// backing store with sync -f. It returns the line for volumeRead, which may
// run in a later pod.
func volumeWrite(oc *CLI, ns, pod, dir string) (string, error) {
	token := "kata-csi-" + getRandomString()
	file := dir + "/" + volumeTestFile
	if _, err := execInKataPod(oc, ns, pod, fmt.Sprintf("echo %s > %s && sync -f %s", token, file, file)); err != nil {
		return "", fmt.Errorf("write %v: %w", file, err)
	}
	return token, nil
}

// volumeRead checks that dir/testfile holds token.
func volumeRead(oc *CLI, ns, pod, dir, token string) error {
	file := dir + "/" + volumeTestFile
	got, err := execInKataPod(oc, ns, pod, "cat "+file)
	if err != nil {
		return fmt.Errorf("read %v: %w", file, err)
	}
	if got != token {
		return fmt.Errorf("read %q from %v, wrote %q", got, file, token)
	}
	return nil
}

// checkVolumeReadWrite writes a unique line to dir/testfile and reads it back
// in the same pod. It returns the line.
func checkVolumeReadWrite(oc *CLI, ns, pod, dir string) (string, error) {
	token, err := volumeWrite(oc, ns, pod, dir)
	if err != nil {
		return "", err
	}
	return token, volumeRead(oc, ns, pod, dir, token)
}

// checkVolumeExec writes a shell script to dir and runs it, proving the
// volume is not mounted noexec in the guest.
func checkVolumeExec(oc *CLI, ns, pod, dir string) error {
	script := dir + "/" + volumeTestScript
	if _, err := execInKataPod(oc, ns, pod,
		fmt.Sprintf(`printf '#!/bin/sh\necho kata-exec\n' > %s && chmod +x %s && sync -f %s`, script, script, script)); err != nil {
		return fmt.Errorf("write %v: %w", script, err)
	}
	return runVolumeScript(oc, ns, pod, dir)
}

// runVolumeScript runs the script checkVolumeExec left in dir, possibly from
// an earlier pod, and checks its output.
func runVolumeScript(oc *CLI, ns, pod, dir string) error {
	script := dir + "/" + volumeTestScript
	out, err := execInKataPod(oc, ns, pod, script)
	if err != nil {
		return fmt.Errorf("run %v: %w", script, err)
	}
	if out != "kata-exec" {
		return fmt.Errorf("%v printed %q, want %q", script, out, "kata-exec")
	}
	return nil
}

// checkFSGroup verifies the fsGroup contract from inside the guest: the
// workload runs as non-root, carries gid as a supplemental group, and dir is
// group-owned by gid. Ownership set by the kubelet on the host is only
// visible here if virtio-fs passes it through.
func checkFSGroup(oc *CLI, ns, pod, dir string, gid int64) error {
	out, err := execInKataPod(oc, ns, pod, fmt.Sprintf("id -u && id -G && stat -c %%g %s", dir))
	if err != nil {
		return fmt.Errorf("read ids and owner of %v: %w", dir, err)
	}
	lines := strings.Split(out, "\n")
	if len(lines) != 3 {
		return fmt.Errorf("unexpected id/stat output %q", out)
	}
	want := strconv.FormatInt(gid, 10)
	switch {
	case lines[0] == "0":
		return fmt.Errorf("workload runs as root, the fsGroup check needs a non-root process")
	case !slices.Contains(strings.Fields(lines[1]), want):
		return fmt.Errorf("groups %q do not include fsGroup %v", lines[1], want)
	case lines[2] != want:
		return fmt.Errorf("%v is group-owned by %v, want fsGroup %v", dir, lines[2], want)
	}
	return nil
}

// guestBlockSysfsPath returns the guest sysfs path of the block device behind
// dev, and fails if dev is not a block device. Kata hot-plugs a raw block
// volume over a virtio transport (virtio-blk or virtio-scsi, per the
// runtime's block_device_driver), so the path runs through a virtio device.
func guestBlockSysfsPath(oc *CLI, ns, pod, dev string) (string, error) {
	script := fmt.Sprintf(`test -b %[1]s && readlink -f /sys/dev/block/$((0x$(stat -c %%t %[1]s))):$((0x$(stat -c %%T %[1]s)))`, dev)
	out, err := execInKataPod(oc, ns, pod, script)
	if err != nil {
		return "", fmt.Errorf("resolve block device %v: %w", dev, err)
	}
	return out, nil
}

// blockWrite writes a unique token at offset 0 of the raw device and flushes
// it. It returns the token for blockRead.
func blockWrite(oc *CLI, ns, pod, dev string) (string, error) {
	token := "kata-blk-" + getRandomString()
	if _, err := execInKataPod(oc, ns, pod,
		fmt.Sprintf("printf %%s %s | dd of=%s conv=notrunc,fsync", token, dev)); err != nil {
		return "", fmt.Errorf("write %v: %w", dev, err)
	}
	return token, nil
}

// blockRead checks that the raw device starts with token.
func blockRead(oc *CLI, ns, pod, dev, token string) error {
	got, err := execInKataPod(oc, ns, pod, fmt.Sprintf("head -c %d %s", len(token), dev))
	if err != nil {
		return fmt.Errorf("read %v: %w", dev, err)
	}
	if got != token {
		return fmt.Errorf("read %q from %v, wrote %q", got, dev, token)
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

// checkPVMappedOnNode verifies the kubelet mapped the raw block PV for the
// pod on its node. A block PV is not mounted; the kubelet links the device
// under the pod's volumeDevices directory and kata hot-plugs it from there.
func checkPVMappedOnNode(oc *CLI, ns, pod, pv string) error {
	out, err := oc.AsAdmin().WithoutNamespace().Run("get").Args(
		"pod", pod, "-n", ns, "-o=jsonpath={.spec.nodeName} {.metadata.uid}",
	).Output()
	if err != nil {
		return fmt.Errorf("get node and UID of pod %v: %w", pod, err)
	}
	node, uid, ok := strings.Cut(out, " ")
	if !ok || node == "" || uid == "" {
		return fmt.Errorf("unexpected node and UID %q for pod %v", out, pod)
	}
	path := fmt.Sprintf("/var/lib/kubelet/pods/%s/volumeDevices/kubernetes.io~csi/%s", uid, pv)
	out, err = DebugNodeWithOptionsAndChroot(oc, node, []string{"-q"}, "/bin/sh", "-c", "ls -l -- "+path)
	if err != nil {
		return fmt.Errorf("PV %v is not mapped for pod %v on node %v: %w", pv, pod, node, err)
	}
	Logf("PV %v device mapping on %v:\n%v", pv, node, out)
	return nil
}
