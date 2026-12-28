package kata

import (
	"os"
	"strings"
	"testing"

	"go.yaml.in/yaml/v3"
)

// These tests render the Go templates offline. They need no cluster and run
// with plain `go test` (TestKataE2E skips itself without KUBECONFIG).

type renderedPod struct {
	Spec struct {
		SecurityContext *struct {
			FSGroup             *int64 `yaml:"fsGroup"`
			FSGroupChangePolicy string `yaml:"fsGroupChangePolicy"`
		} `yaml:"securityContext"`
		Containers []struct {
			VolumeMounts []struct {
				Name      string `yaml:"name"`
				MountPath string `yaml:"mountPath"`
				SubPath   string `yaml:"subPath"`
				ReadOnly  bool   `yaml:"readOnly"`
			} `yaml:"volumeMounts"`
			VolumeDevices []struct {
				Name       string `yaml:"name"`
				DevicePath string `yaml:"devicePath"`
			} `yaml:"volumeDevices"`
		} `yaml:"containers"`
		Volumes []struct {
			Name     string `yaml:"name"`
			EmptyDir *struct {
				Medium    string `yaml:"medium"`
				SizeLimit string `yaml:"sizeLimit"`
			} `yaml:"emptyDir"`
			PersistentVolumeClaim *struct {
				ClaimName string `yaml:"claimName"`
			} `yaml:"persistentVolumeClaim"`
			Ephemeral *struct {
				VolumeClaimTemplate struct {
					Spec renderedClaimSpec `yaml:"spec"`
				} `yaml:"volumeClaimTemplate"`
			} `yaml:"ephemeral"`
		} `yaml:"volumes"`
	} `yaml:"spec"`
}

type renderedClaimSpec struct {
	AccessModes      []string `yaml:"accessModes"`
	VolumeMode       string   `yaml:"volumeMode"`
	StorageClassName *string  `yaml:"storageClassName"`
	Resources        struct {
		Requests struct {
			Storage string `yaml:"storage"`
		} `yaml:"requests"`
	} `yaml:"resources"`
}

type renderedPVC struct {
	Kind     string `yaml:"kind"`
	Metadata struct {
		Name string `yaml:"name"`
	} `yaml:"metadata"`
	Spec renderedClaimSpec `yaml:"spec"`
}

func newTestPod(volumes ...VolumeConfig) *PodDescription {
	pod := NewPodDescription(&TestRunDescription{runtimeClassName: "kata", workloadImage: "img"}, "tmpl")
	pod.name = "tmpl-pod"
	pod.namespace = "unit-" + getRandomString()
	pod.volumes = volumes
	return pod
}

// renderFile reads a rendered manifest, removes it, and decodes it into out.
func renderFile(t *testing.T, path string, out interface{}) string {
	t.Helper()
	t.Cleanup(func() {
		if err := os.Remove(path); err != nil {
			t.Logf("remove %s: %v", path, err)
		}
	})
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read rendered manifest: %v", err)
	}
	if err := yaml.Unmarshal(raw, out); err != nil {
		t.Fatalf("rendered manifest is not valid YAML: %v\n%s", err, raw)
	}
	return string(raw)
}

func renderPod(t *testing.T, pod *PodDescription) (renderedPod, string) {
	t.Helper()
	path, err := processGoTemplate(pod)
	if err != nil {
		t.Fatalf("processGoTemplate: %v", err)
	}
	var out renderedPod
	raw := renderFile(t, path, &out)
	if len(out.Spec.Containers) != 1 {
		t.Fatalf("want 1 container, got %d\n%s", len(out.Spec.Containers), raw)
	}
	return out, raw
}

func TestPodTemplateEmptyDirUnchanged(t *testing.T) {
	// Existing emptyDir callers (C00367, C00192) must render exactly as
	// before the PVC support was added, including the name/path defaults.
	_, raw := renderPod(t, newTestPod(
		VolumeConfig{volumeType: "emptyDir", medium: "Memory", sizeLimit: "1Gi"},
		VolumeConfig{name: "shared-data", volumeType: "emptyDir", mountPath: "/mnt/data"},
	))
	want := `
      volumeMounts:
        - name: container-storage
          mountPath: /var/lib/containers
        - name: shared-data
          mountPath: /mnt/data
  volumes:
    - name: container-storage
      emptyDir:
        medium: Memory
        sizeLimit: 1Gi
    - name: shared-data
      emptyDir:`
	if !strings.HasSuffix(raw, want) {
		t.Fatalf("emptyDir rendering changed.\nwant suffix:%s\ngot:\n%s", want, raw)
	}
	if strings.Contains(raw, "volumeDevices") || strings.Contains(raw, "securityContext:\n    fsGroup") {
		t.Fatalf("unexpected PVC-era fields in emptyDir pod:\n%s", raw)
	}
}

func TestPodTemplateNoVolumes(t *testing.T) {
	_, raw := renderPod(t, newTestPod())
	for _, key := range []string{"volumeMounts", "volumeDevices", "volumes:"} {
		if strings.Contains(raw, key) {
			t.Fatalf("pod without volumes renders %q:\n%s", key, raw)
		}
	}
}

func TestPodTemplatePVCMount(t *testing.T) {
	pod, raw := renderPod(t, newTestPod(VolumeConfig{
		name:       "data",
		volumeType: volumeTypePVC,
		claimName:  "pvc-1",
		mountPath:  "/mnt/storage",
		subPath:    "sandbox",
		readOnly:   true,
	}))
	c := pod.Spec.Containers[0]
	if len(c.VolumeMounts) != 1 || len(c.VolumeDevices) != 0 {
		t.Fatalf("want 1 mount and 0 devices:\n%s", raw)
	}
	m := c.VolumeMounts[0]
	if m.Name != "data" || m.MountPath != "/mnt/storage" || m.SubPath != "sandbox" || !m.ReadOnly {
		t.Fatalf("wrong mount %+v:\n%s", m, raw)
	}
	v := pod.Spec.Volumes[0]
	if v.PersistentVolumeClaim == nil || v.PersistentVolumeClaim.ClaimName != "pvc-1" || v.EmptyDir != nil {
		t.Fatalf("wrong volume source:\n%s", raw)
	}
}

func TestPodTemplateBlockDevice(t *testing.T) {
	pod, raw := renderPod(t, newTestPod(VolumeConfig{
		name:       "blk",
		volumeType: volumeTypePVC,
		claimName:  "pvc-blk",
		mountPath:  "/dev/xvdk",
		block:      true,
	}))
	c := pod.Spec.Containers[0]
	if len(c.VolumeMounts) != 0 || strings.Contains(raw, "volumeMounts") {
		t.Fatalf("block volume must not render volumeMounts:\n%s", raw)
	}
	if len(c.VolumeDevices) != 1 || c.VolumeDevices[0].Name != "blk" || c.VolumeDevices[0].DevicePath != "/dev/xvdk" {
		t.Fatalf("wrong volumeDevices:\n%s", raw)
	}
}

func TestPodTemplateMixedVolumes(t *testing.T) {
	pod, raw := renderPod(t, newTestPod(
		VolumeConfig{name: "scratch", volumeType: "emptyDir", mountPath: "/scratch"},
		VolumeConfig{name: "fs", volumeType: volumeTypePVC, claimName: "pvc-fs", mountPath: "/mnt/fs"},
		VolumeConfig{name: "blk", volumeType: volumeTypePVC, claimName: "pvc-blk", mountPath: "/dev/xvdk", block: true},
	))
	c := pod.Spec.Containers[0]
	if len(c.VolumeMounts) != 2 || len(c.VolumeDevices) != 1 || len(pod.Spec.Volumes) != 3 {
		t.Fatalf("want 2 mounts, 1 device, 3 volumes:\n%s", raw)
	}
}

func TestPodTemplateEphemeralVolume(t *testing.T) {
	claim := NewPVCDescription("ignored")
	claim.storageClass = "gp3-csi"
	pod, raw := renderPod(t, newTestPod(
		VolumeConfig{name: "eph", volumeType: volumeTypeEphemeral, mountPath: "/mnt/eph", claim: claim},
		VolumeConfig{name: "eph-default", volumeType: volumeTypeEphemeral, mountPath: "/mnt/eph2", claim: NewPVCDescription("ignored")},
	))
	eph := pod.Spec.Volumes[0].Ephemeral
	if eph == nil {
		t.Fatalf("missing ephemeral source:\n%s", raw)
	}
	spec := eph.VolumeClaimTemplate.Spec
	if len(spec.AccessModes) != 1 || spec.AccessModes[0] != accessModeRWO || spec.VolumeMode != volumeModeFilesystem ||
		spec.StorageClassName == nil || *spec.StorageClassName != "gp3-csi" || spec.Resources.Requests.Storage != defaultPVCSize {
		t.Fatalf("wrong claim template %+v:\n%s", spec, raw)
	}
	if pod.Spec.Volumes[1].Ephemeral.VolumeClaimTemplate.Spec.StorageClassName != nil {
		t.Fatalf("empty storageClass must omit storageClassName:\n%s", raw)
	}
}

func TestPodTemplateFSGroup(t *testing.T) {
	var rootGroup, sccGroup int64 = 0, 1000680000
	for _, tc := range []struct {
		name   string
		group  *int64
		policy string
	}{
		{name: "unset"},
		{name: "zero is rendered", group: &rootGroup},
		{name: "with policy", group: &sccGroup, policy: "OnRootMismatch"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			p := newTestPod()
			p.fsGroup = tc.group
			p.fsGroupChangePolicy = tc.policy
			pod, raw := renderPod(t, p)
			sc := pod.Spec.SecurityContext
			if tc.group == nil {
				if sc != nil {
					t.Fatalf("unset fsGroup must not render a pod securityContext:\n%s", raw)
				}
				return
			}
			if sc == nil || sc.FSGroup == nil || *sc.FSGroup != *tc.group || sc.FSGroupChangePolicy != tc.policy {
				t.Fatalf("wrong pod securityContext:\n%s", raw)
			}
		})
	}
}

func TestVolumeConfigValidate(t *testing.T) {
	for _, tc := range []struct {
		name string
		vol  VolumeConfig
	}{
		{"missing type", VolumeConfig{name: "v"}},
		{"pvc without claimName", VolumeConfig{name: "v", volumeType: volumeTypePVC}},
		{"ephemeral without claim", VolumeConfig{name: "v", volumeType: volumeTypeEphemeral}},
		{"block with subPath", VolumeConfig{name: "v", volumeType: volumeTypePVC, claimName: "c", block: true, subPath: "s"}},
		{"block readOnly", VolumeConfig{name: "v", volumeType: volumeTypePVC, claimName: "c", block: true, readOnly: true}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := processGoTemplate(newTestPod(tc.vol)); err == nil {
				t.Fatalf("expected an error for %+v", tc.vol)
			}
		})
	}
}

func TestParseSCCRangeStart(t *testing.T) {
	for _, tc := range []struct {
		value   string
		want    int64
		wantErr bool
	}{
		{value: "1000680000/10000", want: 1000680000},
		{value: "1000680000-1000689999", want: 1000680000},
		{value: "1000680000/10000,1000700000/10000", want: 1000680000},
		{value: "", wantErr: true},
		{value: "abc/10", wantErr: true},
	} {
		t.Run(tc.value, func(t *testing.T) {
			got, err := parseSCCRangeStart(tc.value)
			if (err != nil) != tc.wantErr || got != tc.want {
				t.Fatalf("parseSCCRangeStart(%q) = %d, %v; want %d, error %v", tc.value, got, err, tc.want, tc.wantErr)
			}
		})
	}
}

func TestPVCTemplate(t *testing.T) {
	for _, tc := range []struct {
		name         string
		storageClass string
	}{
		{"default class", ""},
		{"explicit class", "managed-csi"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			pvc := NewPVCDescription("unit")
			pvc.name = "pvc-unit"
			pvc.namespace = "unit-" + getRandomString()
			pvc.storageClass = tc.storageClass
			pvc.volumeMode = "Block"
			path, err := processPVCGoTemplate(pvc)
			if err != nil {
				t.Fatalf("processPVCGoTemplate: %v", err)
			}
			var out renderedPVC
			raw := renderFile(t, path, &out)
			if out.Kind != "PersistentVolumeClaim" || out.Metadata.Name != "pvc-unit" || out.Spec.VolumeMode != "Block" ||
				len(out.Spec.AccessModes) != 1 || out.Spec.AccessModes[0] != accessModeRWO || out.Spec.Resources.Requests.Storage != defaultPVCSize {
				t.Fatalf("wrong PVC:\n%s", raw)
			}
			gotClass := out.Spec.StorageClassName != nil
			if gotClass != (tc.storageClass != "") || (gotClass && *out.Spec.StorageClassName != tc.storageClass) {
				t.Fatalf("storageClassName mismatch for %q:\n%s", tc.storageClass, raw)
			}
		})
	}
}
