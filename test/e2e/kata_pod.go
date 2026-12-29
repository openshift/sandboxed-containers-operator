package kata

import (
	"cmp"
	"fmt"
	"strconv"
	"time"

	"github.com/onsi/ginkgo/v2"
	"github.com/onsi/gomega"
)

const (
	// defaultVolumeName and defaultMountPath apply when a VolumeConfig leaves
	// name or mountPath empty.
	defaultVolumeName = "container-storage"
	defaultMountPath  = "/var/lib/containers"

	volumeTypePVC       = "persistentVolumeClaim"
	volumeTypeEphemeral = "ephemeral"
)

// PodDescription describes a kata pod to be created from a Go template.
type PodDescription struct {
	name             string
	baseName         string
	namespace        string
	runtimeClassName string
	image            string
	phase            string
	template         string
	timeout          time.Duration
	pollInterval     time.Duration
	attributes       map[string]interface{}
	annotations      map[string]string
	volumes          []VolumeConfig
	// fsGroup sets the pod-level securityContext.fsGroup when non-nil.
	fsGroup *int64
	// fsGroupChangePolicy is OnRootMismatch or Always; it renders only with fsGroup.
	fsGroupChangePolicy string
}

// VolumeConfig describes a pod volume and how the workload container uses it.
//
// volumeType selects the volume source: any key that takes medium and
// sizeLimit (emptyDir), volumeTypePVC with claimName, or volumeTypeEphemeral
// with claim. When block is true the volume is exposed as a raw device at
// mountPath through volumeDevices instead of being mounted.
type VolumeConfig struct {
	name       string
	mountPath  string
	volumeType string
	sizeLimit  string
	medium     string
	claimName  string
	subPath    string
	readOnly   bool
	block      bool
	// claim is the volumeClaimTemplate spec of a generic ephemeral volume.
	// Its name and namespace are ignored: Kubernetes names the claim
	// <pod>-<volume> in the pod namespace.
	claim *PVCDescription
}

// validate rejects combinations the pod template cannot render correctly.
func (v VolumeConfig) validate() error {
	switch {
	case v.volumeType == "":
		return fmt.Errorf("volume %q: volumeType is required", v.name)
	case v.volumeType == volumeTypePVC && v.claimName == "":
		return fmt.Errorf("volume %q: %s requires claimName", v.name, volumeTypePVC)
	case v.volumeType == volumeTypeEphemeral && v.claim == nil:
		return fmt.Errorf("volume %q: %s requires claim", v.name, volumeTypeEphemeral)
	case v.block && (v.subPath != "" || v.readOnly):
		return fmt.Errorf("volume %q: subPath and readOnly do not apply to block devices", v.name)
	}
	return nil
}

// NewPodDescription returns a PodDescription with defaults from the test run config.
func NewPodDescription(testrun *TestRunDescription, baseName string) *PodDescription {
	return &PodDescription{
		baseName:         baseName,
		runtimeClassName: testrun.runtimeClassName,
		image:            testrun.workloadImage,
		phase:            podRunState,
		timeout:          podSnooze * time.Second,
		pollInterval:     10 * time.Second,
		attributes:       make(map[string]interface{}),
		annotations:      make(map[string]string),
		volumes:          []VolumeConfig{},
	}
}

func createKataPodFromDescription(oc *CLI, pod *PodDescription) error {
	if pod.namespace == "" {
		pod.namespace = oc.Namespace()
	}
	if pod.name == "" {
		pod.name = getRandomString() + "-" + pod.baseName
	}

	configFile, err := processGoTemplate(pod)
	if err != nil {
		return err
	}

	ginkgo.By(fmt.Sprintf("Applying pod configuration from %s", configFile))
	_, err = oc.AsAdmin().WithoutNamespace().Run("apply").Args("-f", configFile, "-n", pod.namespace).Output()
	if err != nil {
		return fmt.Errorf("could not apply configFile %v: %v", configFile, err)
	}

	ginkgo.By(fmt.Sprintf("Checking if pod %v reaches phase %v", pod.name, pod.phase))
	_, err = checkResourceJsonpath(oc, "pod", pod.name, pod.namespace,
		"-o=jsonpath={.status.phase}", pod.phase, pod.timeout, pod.pollInterval)
	if err != nil {
		return fmt.Errorf("pod (%v) did not reach phase %v: %v", pod.name, pod.phase, err)
	}

	actualRC, err := oc.AsAdmin().WithoutNamespace().Run("get").Args(
		"pods", pod.name, "-n", pod.namespace, "-o=jsonpath={.spec.runtimeClassName}",
	).Output()
	if err != nil || actualRC != pod.runtimeClassName {
		return fmt.Errorf("pod %v has wrong runtime %v, expecting %v: %v",
			pod.name, actualRC, pod.runtimeClassName, err)
	}

	return nil
}

// createKataPodWithCleanup creates the pod, fails the spec if it does not
// run, and deletes it when the spec ends. The cleanup is registered first
// because createKataPodFromDescription can fail the spec from inside, and a
// pod left behind holds its volumes until the deletion timeout. The cleanup
// reads the name the create call assigns and is a no-op for a pod the spec
// already deleted.
func createKataPodWithCleanup(oc *CLI, pod *PodDescription) {
	ginkgo.DeferCleanup(func() {
		if pod.name != "" {
			deleteKataResource(oc, "pod", pod.namespace, pod.name)
		}
	})
	err := createKataPodFromDescription(oc, pod)
	gomega.ExpectWithOffset(1, err).NotTo(gomega.HaveOccurred(), "failed to create kata pod %v", pod.baseName)
}

func processGoTemplate(pod *PodDescription) (string, error) {
	pod.template = getTemplatePath("kataPodDefaultTemplate.go.tmpl")
	configFile := setConfigFilePath(getRandomString()+"Pod-common.yaml", pod.namespace)

	if pod.attributes["name"] == nil {
		pod.attributes["name"] = pod.name
	}
	if pod.attributes["runtimeClassName"] == nil {
		pod.attributes["runtimeClassName"] = pod.runtimeClassName
	}
	if pod.attributes["image"] == nil {
		pod.attributes["image"] = pod.image
	}

	if len(pod.annotations) > 0 && pod.attributes["annotations"] == nil {
		annotationList := make([]string, 0, len(pod.annotations))
		for key, value := range pod.annotations {
			annotationList = append(annotationList, fmt.Sprintf("%s%s: \"%s\"", kataAnnotationPrefix, key, value))
		}
		pod.attributes["annotations"] = annotationList
	}

	if pod.fsGroup != nil {
		// A string, not an int64: the template's `if` treats 0 as unset.
		pod.attributes["fsGroup"] = strconv.FormatInt(*pod.fsGroup, 10)
		if pod.fsGroupChangePolicy != "" {
			pod.attributes["fsGroupChangePolicy"] = pod.fsGroupChangePolicy
		}
	}

	if err := setVolumeAttributes(pod); err != nil {
		return "", err
	}

	err := createConfigFileFromTemplate(pod.attributes, pod.template, configFile)
	if err != nil {
		return "", fmt.Errorf("failed to process Go template: %v", err)
	}

	return configFile, nil
}

// setVolumeAttributes splits pod.volumes into the volumeMounts, volumeDevices
// and volumes lists the pod template ranges over.
func setVolumeAttributes(pod *PodDescription) error {
	if len(pod.volumes) == 0 {
		return nil
	}

	var mounts, devices, volumes []map[string]interface{}
	for _, vol := range pod.volumes {
		if err := vol.validate(); err != nil {
			return err
		}
		name := cmp.Or(vol.name, defaultVolumeName)
		path := cmp.Or(vol.mountPath, defaultMountPath)

		if vol.block {
			devices = append(devices, map[string]interface{}{"name": name, "devicePath": path})
		} else {
			mounts = append(mounts, map[string]interface{}{
				"name":      name,
				"mountPath": path,
				"subPath":   vol.subPath,
				"readOnly":  vol.readOnly,
			})
		}

		source := map[string]interface{}{
			"name":      name,
			"type":      vol.volumeType,
			"medium":    vol.medium,
			"sizeLimit": vol.sizeLimit,
			"claimName": vol.claimName,
		}
		if vol.claim != nil {
			source["accessMode"] = vol.claim.accessMode
			source["volumeMode"] = vol.claim.volumeMode
			source["storageClass"] = vol.claim.storageClass
			source["size"] = vol.claim.size
		}
		volumes = append(volumes, source)
	}

	if len(mounts) > 0 {
		pod.attributes["volumeMounts"] = mounts
	}
	if len(devices) > 0 {
		pod.attributes["volumeDevices"] = devices
	}
	pod.attributes["volumes"] = volumes
	return nil
}
