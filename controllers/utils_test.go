package controllers

import (
	"os"
	"path/filepath"
	"testing"
)

// podvmYAMLsDir is the on-disk location of the committed pod VM job and
// image-config YAMLs, relative to this test file (controllers/). At runtime
// the operator reads them from peerpodsImageJobsPathLocation
// ("/config/peerpods/podvm") inside the image.
const podvmYAMLsDir = "../config/peerpods/podvm"

// TestPodVMJobYAMLsAreValid parses every committed osc-podvm-*-job.yaml
// through the exact same code path the image generator uses when it creates
// a pod VM image job (createJobFromFile -> parseJobYAML). A malformed job
// file fails here instead of only when the KataConfig reconcile tries to
// create the job on a live cluster.
func TestPodVMJobYAMLsAreValid(t *testing.T) {
	matches, err := filepath.Glob(filepath.Join(podvmYAMLsDir, "*-job.yaml"))
	if err != nil {
		t.Fatalf("failed to glob pod VM job YAMLs: %v", err)
	}
	if len(matches) == 0 {
		t.Fatalf("no pod VM job YAMLs found in %s", podvmYAMLsDir)
	}

	for _, file := range matches {
		file := file
		t.Run(filepath.Base(file), func(t *testing.T) {
			yamlData, err := os.ReadFile(file)
			if err != nil {
				t.Fatalf("failed to read %s: %v", file, err)
			}

			job, err := parseJobYAML(yamlData)
			if err != nil {
				t.Fatalf("parseJobYAML(%s) returned error: %v", file, err)
			}

			if job.Kind != "Job" {
				t.Errorf("%s: expected Kind=Job, got %q", file, job.Kind)
			}
			if job.Name == "" {
				t.Errorf("%s: expected a non-empty metadata.name", file)
			}
			// createJobFromFile unconditionally indexes Containers[0]
			// (and InitContainers[0] for the create job), so a job
			// without containers would panic at runtime.
			if len(job.Spec.Template.Spec.Containers) == 0 {
				t.Errorf("%s: expected at least one container in the pod template", file)
			}
		})
	}
}

// TestPodVMImageConfigMapYAMLsAreValid parses every committed
// [provider]-podvm-image-cm.yaml through the same code path the image
// generator uses (createImageConfigMapFromFile -> parseConfigMapYAML).
func TestPodVMImageConfigMapYAMLsAreValid(t *testing.T) {
	matches, err := filepath.Glob(filepath.Join(podvmYAMLsDir, "*-podvm-image-cm.yaml"))
	if err != nil {
		t.Fatalf("failed to glob pod VM image ConfigMap YAMLs: %v", err)
	}
	if len(matches) == 0 {
		t.Fatalf("no pod VM image ConfigMap YAMLs found in %s", podvmYAMLsDir)
	}

	for _, file := range matches {
		file := file
		t.Run(filepath.Base(file), func(t *testing.T) {
			yamlData, err := os.ReadFile(file)
			if err != nil {
				t.Fatalf("failed to read %s: %v", file, err)
			}

			cm, err := parseConfigMapYAML(yamlData)
			if err != nil {
				t.Fatalf("parseConfigMapYAML(%s) returned error: %v", file, err)
			}

			if cm.Kind != "ConfigMap" {
				t.Errorf("%s: expected Kind=ConfigMap, got %q", file, cm.Kind)
			}
			if cm.Name == "" {
				t.Errorf("%s: expected a non-empty metadata.name", file)
			}
			// updateImageConfigMap writes keys into cm.Data, which is
			// nil for a ConfigMap without a data section, so every
			// committed image cm must carry a data map.
			if cm.Data == nil {
				t.Errorf("%s: expected a non-nil data map", file)
			}
		})
	}
}

// TestPodVMParseYAMLErrorsOnMalformedInput guards the parse helpers against
// silently accepting broken YAML: both parsers must return an error instead
// of a half-populated object.
func TestPodVMParseYAMLErrorsOnMalformedInput(t *testing.T) {
	malformed := []byte("metadata:\n  name: [unclosed")

	if _, err := parseJobYAML(malformed); err == nil {
		t.Error("parseJobYAML(malformed) expected an error, got nil")
	}
	if _, err := parseConfigMapYAML(malformed); err == nil {
		t.Error("parseConfigMapYAML(malformed) expected an error, got nil")
	}
}
