package controllers

import (
	"context"
	"testing"

	configv1 "github.com/openshift/api/config/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
)

func TestResolveExtensionTagFromMap(t *testing.T) {
	tests := []struct {
		name       string
		tagMap     map[string]string
		versionStr string
		expected   string
	}{
		{
			name: "OCP 5.x resolves to rhel-coreos-10-extensions",
			tagMap: map[string]string{
				"rhel-coreos-10-extensions": "quay.io/openshift-release-dev/ocp-v5.0-art-latest@sha256:el10ext",
				"rhel-coreos-extensions":    "quay.io/openshift-release-dev/ocp-v5.0-art-latest@sha256:el9ext",
			},
			versionStr: "5.0.0-ec.1",
			expected:   "quay.io/openshift-release-dev/ocp-v5.0-art-latest@sha256:el10ext",
		},
		{
			name: "OCP 5.x returns empty if rhel-coreos-10-extensions missing",
			tagMap: map[string]string{
				"rhel-coreos-extensions": "quay.io/openshift-release-dev/ocp-v5.0-art-latest@sha256:el9ext",
			},
			versionStr: "5.0.3",
			expected:   "",
		},
		{
			name: "OCP 4.x resolves to rhel-coreos-extensions",
			tagMap: map[string]string{
				"rhel-coreos-10-extensions": "quay.io/openshift-release-dev/ocp-v5.0-art-latest@sha256:el10ext",
				"rhel-coreos-extensions":    "quay.io/openshift-release-dev/ocp-v4.18-art-latest@sha256:el9ext",
			},
			versionStr: "4.18.0-0.nightly-2024-11-20",
			expected:   "quay.io/openshift-release-dev/ocp-v4.18-art-latest@sha256:el9ext",
		},
		{
			name: "Unrecognized version defaults to rhel-coreos-extensions",
			tagMap: map[string]string{
				"rhel-coreos-extensions": "quay.io/openshift-release-dev/ocp-v4.18-art-latest@sha256:el9ext",
			},
			versionStr: "custom-build",
			expected:   "quay.io/openshift-release-dev/ocp-v4.18-art-latest@sha256:el9ext",
		},
		{
			name: "Empty match when no extension tags exist",
			tagMap: map[string]string{
				"cluster-version-operator": "quay.io/openshift/cvo@sha256:cvo",
				"machine-config-operator":  "quay.io/openshift/mco@sha256:mco",
			},
			versionStr: "5.0.0",
			expected:   "",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			result := ResolveExtensionTagFromMap(tt.tagMap, tt.versionStr)
			if result != tt.expected {
				t.Errorf("ResolveExtensionTagFromMap() = %v, want %v", result, tt.expected)
			}
		})
	}
}

func TestGetOpenshiftVersion(t *testing.T) {
	scheme := runtime.NewScheme()
	_ = configv1.AddToScheme(scheme)

	tests := []struct {
		name        string
		cv          *configv1.ClusterVersion
		expectedVer string
		expectErr   bool
	}{
		{
			name: "Standard desired version 4.18.2",
			cv: &configv1.ClusterVersion{
				ObjectMeta: metav1.ObjectMeta{Name: "version"},
				Status: configv1.ClusterVersionStatus{
					Desired: configv1.Release{Version: "4.18.2"},
				},
			},
			expectedVer: "4.18",
			expectErr:   false,
		},
		{
			name: "OCP 5.0 pre-release version",
			cv: &configv1.ClusterVersion{
				ObjectMeta: metav1.ObjectMeta{Name: "version"},
				Status: configv1.ClusterVersionStatus{
					Desired: configv1.Release{Version: "5.0.0-ec.1"},
				},
			},
			expectedVer: "5.0",
			expectErr:   false,
		},
		{
			name: "Desired version empty but history present",
			cv: &configv1.ClusterVersion{
				ObjectMeta: metav1.ObjectMeta{Name: "version"},
				Status: configv1.ClusterVersionStatus{
					History: []configv1.UpdateHistory{
						{Version: "5.0.3", State: configv1.CompletedUpdate},
					},
				},
			},
			expectedVer: "5.0",
			expectErr:   false,
		},
		{
			name: "Desired version empty but DesiredUpdate in spec",
			cv: &configv1.ClusterVersion{
				ObjectMeta: metav1.ObjectMeta{Name: "version"},
				Spec: configv1.ClusterVersionSpec{
					DesiredUpdate: &configv1.Update{Version: "4.20.0-nightly"},
				},
			},
			expectedVer: "4.20",
			expectErr:   false,
		},
		{
			name: "Invalid single token format",
			cv: &configv1.ClusterVersion{
				ObjectMeta: metav1.ObjectMeta{Name: "version"},
				Status: configv1.ClusterVersionStatus{
					Desired: configv1.Release{Version: "invalidversion"},
				},
			},
			expectedVer: "",
			expectErr:   true,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			client := fake.NewClientBuilder().WithScheme(scheme).WithObjects(tt.cv).Build()
			ver, err := GetOpenshiftVersion(context.Background(), client)
			if (err != nil) != tt.expectErr {
				t.Fatalf("GetOpenshiftVersion() error = %v, expectErr %v", err, tt.expectErr)
			}
			if ver != tt.expectedVer {
				t.Errorf("GetOpenshiftVersion() = %v, want %v", ver, tt.expectedVer)
			}
		})
	}
}

func TestIsConsolePluginSupported(t *testing.T) {
	tests := []struct {
		version  string
		expected bool
	}{
		{"4.21", false},
		{"4.21.9", false},
		{"4.22", true},
		{"4.22.0", true},
		{"4.23", true},
		{"5.0", true},
		{"5.0.1", true},
		{"6.0", true},
		{"invalid", false},
	}

	for _, tt := range tests {
		t.Run(tt.version, func(t *testing.T) {
			res := IsConsolePluginSupported(tt.version)
			if res != tt.expected {
				t.Errorf("IsConsolePluginSupported(%q) = %v, want %v", tt.version, res, tt.expected)
			}
		})
	}
}

func TestGetReleaseImage(t *testing.T) {
	scheme := runtime.NewScheme()
	_ = configv1.AddToScheme(scheme)

	tests := []struct {
		name          string
		cv            *configv1.ClusterVersion
		expectedImage string
		expectErr     bool
	}{
		{
			name: "Desired image present",
			cv: &configv1.ClusterVersion{
				ObjectMeta: metav1.ObjectMeta{Name: "version"},
				Status: configv1.ClusterVersionStatus{
					Desired: configv1.Release{Image: "quay.io/openshift-release-dev/ocp-release:4.18.0-x86_64"},
				},
			},
			expectedImage: "quay.io/openshift-release-dev/ocp-release:4.18.0-x86_64",
			expectErr:     false,
		},
		{
			name: "No desired image",
			cv: &configv1.ClusterVersion{
				ObjectMeta: metav1.ObjectMeta{Name: "version"},
				Status: configv1.ClusterVersionStatus{
					Desired: configv1.Release{Image: ""},
				},
			},
			expectedImage: "",
			expectErr:     true,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			client := fake.NewClientBuilder().WithScheme(scheme).WithObjects(tt.cv).Build()
			img, err := GetReleaseImage(context.Background(), client)
			if (err != nil) != tt.expectErr {
				t.Fatalf("GetReleaseImage() error = %v, expectErr %v", err, tt.expectErr)
			}
			if img != tt.expectedImage {
				t.Errorf("GetReleaseImage() = %v, want %v", img, tt.expectedImage)
			}
		})
	}
}

func TestGetExtensionImage_Overrides(t *testing.T) {
	scheme := runtime.NewScheme()
	_ = configv1.AddToScheme(scheme)
	client := fake.NewClientBuilder().WithScheme(scheme).Build()

	t.Setenv("RELATED_IMAGE_KATA_EXTENSION", "quay.io/test/kata-ext:override")
	img, isOverride, err := GetExtensionImage(context.Background(), client)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if !isOverride {
		t.Errorf("expected isOverride=true")
	}
	if img != "quay.io/test/kata-ext:override" {
		t.Errorf("got %q, want %q", img, "quay.io/test/kata-ext:override")
	}
}
