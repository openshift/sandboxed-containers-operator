/*

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package controllers

import (
	"context"
	"fmt"
	"strings"
	"testing"

	"github.com/go-logr/logr"
	configv1 "github.com/openshift/api/config/v1"
	kataconfigurationv1 "github.com/openshift/sandboxed-containers-operator/api/v1"
	admissionregv1 "k8s.io/api/admissionregistration/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
)

func newVAPTestReconciler(t *testing.T, vapSupport VAPSupportState, objs ...client.Object) (*KataConfigOpenShiftReconciler, client.Client) {
	t.Helper()

	scheme := runtime.NewScheme()
	if err := admissionregv1.AddToScheme(scheme); err != nil {
		t.Fatal(err)
	}
	// GetOpenshiftVersion reads a ClusterVersion during re-detection on
	// VAPSupportUnknown.
	if err := configv1.Install(scheme); err != nil {
		t.Fatal(err)
	}
	// enqueueKataConfigs lists KataConfigs.
	if err := kataconfigurationv1.AddToScheme(scheme); err != nil {
		t.Fatal(err)
	}

	cl := fake.NewClientBuilder().WithScheme(scheme).WithObjects(objs...).Build()
	r := &KataConfigOpenShiftReconciler{
		Client:     cl,
		Log:        logr.Discard(),
		Scheme:     scheme,
		VAPSupport: vapSupport,
	}
	// ensurePeerPodVAP sets a controller owner reference to the KataConfig,
	// so the reconciler must hold one; the singleton is named like the
	// production default for realism.
	r.kataConfig = &kataconfigurationv1.KataConfig{
		ObjectMeta: metav1.ObjectMeta{Name: "example-kataconfig"},
	}
	return r, cl
}

// clusterVersion returns a ClusterVersion CR reporting the given version, for
// the reconcile-time re-detection tests.
func clusterVersion(t *testing.T, version string) *configv1.ClusterVersion {
	t.Helper()
	cv := &configv1.ClusterVersion{ObjectMeta: metav1.ObjectMeta{Name: "version"}}
	cv.Status.Desired.Version = version
	return cv
}

func TestIsVAPSupported(t *testing.T) {
	tests := []struct {
		version string
		want    bool
	}{
		{"4.17", true},   // first OCP version with GA ValidatingAdmissionPolicy
		{"4.18.7", true}, // patch versions parse
		{"4.20", true},
		{"4.16", false},   // VAP unavailable
		{"4.12.9", false}, // pre-VAP
		{"5.0", true},     // no upper bound
		{"5.1", true},     // upgraded clusters keep role aggregation
		{"5.2", true},     // same
		{"", false},       // undetected version fails closed
		{"garbage", false},
	}
	for _, tc := range tests {
		if got := IsVAPSupported(tc.version); got != tc.want {
			t.Errorf("IsVAPSupported(%q) = %v, want %v", tc.version, got, tc.want)
		}
	}
}

func TestRenderPeerPodVAP(t *testing.T) {
	policy, binding := renderPeerPodVAP()

	if policy.Name != peerPodVAPName {
		t.Errorf("policy name = %q, want %q", policy.Name, peerPodVAPName)
	}
	if policy.Spec.FailurePolicy == nil || *policy.Spec.FailurePolicy != admissionregv1.Fail {
		t.Error("expected failurePolicy Fail (fail closed)")
	}

	rule := policy.Spec.MatchConstraints.ResourceRules[0]
	if got, want := rule.APIGroups[0], "confidentialcontainers.org"; got != want {
		t.Errorf("apiGroup = %q, want %q", got, want)
	}
	if got, want := rule.APIVersions[0], "v1alpha1"; got != want {
		t.Errorf("apiVersion = %q, want %q", got, want)
	}
	if got, want := rule.Resources[0], "peerpods"; got != want {
		t.Errorf("resource = %q, want %q", got, want)
	}
	wantOps := []admissionregv1.OperationType{
		admissionregv1.Create,
		admissionregv1.Update,
	}
	if len(rule.Operations) != len(wantOps) {
		t.Fatalf("operations = %v, want %v", rule.Operations, wantOps)
	}
	for i, op := range wantOps {
		if rule.Operations[i] != op {
			t.Errorf("operations[%d] = %v, want %v", i, rule.Operations[i], op)
		}
	}

	varByName := map[string]string{}
	for _, v := range policy.Spec.Variables {
		varByName[v.Name] = v.Expression
	}
	if want := fmt.Sprintf("system:serviceaccount:%s:default", OperatorNamespace); !strings.Contains(varByName["isOscController"], want) {
		t.Errorf("isOscController expression %q does not contain the operator ServiceAccount %q", varByName["isOscController"], want)
	}
	if _, ok := varByName["isClusterAdmin"]; !ok {
		t.Error("expected an isClusterAdmin variable")
	}
	if expr, ok := varByName["metadataOnlyUpdate"]; !ok {
		t.Error("expected a metadataOnlyUpdate variable")
	} else if !strings.Contains(expr, "object.spec == oldObject.spec") {
		t.Errorf("metadataOnlyUpdate expression %q must compare spec against oldObject.spec", expr)
	}
	validation := policy.Spec.Validations[0]
	if want := "variables.isOscController || variables.isClusterAdmin || variables.metadataOnlyUpdate"; validation.Expression != want {
		t.Errorf("validation expression = %q, want %q", validation.Expression, want)
	}
	if validation.Reason == nil || *validation.Reason != metav1.StatusReasonForbidden {
		t.Error("expected validation reason Forbidden")
	}
	// The API server compiles this as CEL: the double quotes must survive
	// the Go-level concatenation or the expression is unterminated.
	msg := validation.MessageExpression
	if !strings.HasPrefix(msg, `"`) || !strings.HasSuffix(msg, `"`) {
		t.Errorf("messageExpression must be a double-quoted CEL string literal, got %q", msg)
	}
	if strings.Contains(msg, `'`) {
		t.Errorf("messageExpression must not contain single quotes, got %q", msg)
	}

	if binding.Name != peerPodVAPName {
		t.Errorf("binding name = %q, want %q", binding.Name, peerPodVAPName)
	}
	if binding.Spec.PolicyName != peerPodVAPName {
		t.Errorf("binding policyName = %q, want %q", binding.Spec.PolicyName, peerPodVAPName)
	}
	wantActions := []admissionregv1.ValidationAction{admissionregv1.Deny, admissionregv1.Audit}
	if len(binding.Spec.ValidationActions) != len(wantActions) {
		t.Fatalf("validationActions = %v, want %v", binding.Spec.ValidationActions, wantActions)
	}
	for i, a := range wantActions {
		if binding.Spec.ValidationActions[i] != a {
			t.Errorf("validationActions[%d] = %v, want %v", i, binding.Spec.ValidationActions[i], a)
		}
	}
}

func TestEnsurePeerPodVAPCreatesPolicyAndBinding(t *testing.T) {
	r, cl := newVAPTestReconciler(t, VAPSupportYes)

	if err := r.ensurePeerPodVAP(context.Background()); err != nil {
		t.Fatalf("ensurePeerPodVAP returned an error: %v", err)
	}

	policy := &admissionregv1.ValidatingAdmissionPolicy{}
	if err := cl.Get(context.Background(), types.NamespacedName{Name: peerPodVAPName}, policy); err != nil {
		t.Fatalf("expected the policy to be created: %v", err)
	}
	binding := &admissionregv1.ValidatingAdmissionPolicyBinding{}
	if err := cl.Get(context.Background(), types.NamespacedName{Name: peerPodVAPName}, binding); err != nil {
		t.Fatalf("expected the binding to be created: %v", err)
	}
}

func TestEnsurePeerPodVAPCorrectsDrift(t *testing.T) {
	r, cl := newVAPTestReconciler(t, VAPSupportYes)
	ctx := context.Background()

	if err := r.ensurePeerPodVAP(ctx); err != nil {
		t.Fatalf("initial ensure failed: %v", err)
	}

	// Simulate drift: an admin (or anything) rewrites the policy to allow
	// all operations by dropping the DELETE match and breaking the
	// validation expression.
	policy := &admissionregv1.ValidatingAdmissionPolicy{}
	if err := cl.Get(ctx, types.NamespacedName{Name: peerPodVAPName}, policy); err != nil {
		t.Fatal(err)
	}
	policy.Spec.MatchConstraints.ResourceRules[0].Operations = []admissionregv1.OperationType{admissionregv1.Create}
	policy.Spec.Validations[0].Expression = "true"
	if err := cl.Update(ctx, policy); err != nil {
		t.Fatal(err)
	}

	// The next reconcile must restore the desired state.
	if err := r.ensurePeerPodVAP(ctx); err != nil {
		t.Fatalf("drift-correcting ensure failed: %v", err)
	}

	policy = &admissionregv1.ValidatingAdmissionPolicy{}
	if err := cl.Get(ctx, types.NamespacedName{Name: peerPodVAPName}, policy); err != nil {
		t.Fatal(err)
	}
	if got := len(policy.Spec.MatchConstraints.ResourceRules[0].Operations); got != 2 {
		t.Errorf("expected the operations to be restored, got %d", got)
	}
	if policy.Spec.Validations[0].Expression == "true" {
		t.Error("expected the validation expression to be restored")
	}
}

func TestEnsurePeerPodVAPSkipsOnUnsupportedOCP(t *testing.T) {
	// On OCP < 4.17 the reconcile must be a no-op rather than an error, so
	// peer pods keep working. The delete in this branch is a no-op when
	// nothing exists.
	r, cl := newVAPTestReconciler(t, VAPSupportNo)

	if err := r.ensurePeerPodVAP(context.Background()); err != nil {
		t.Fatalf("ensurePeerPodVAP returned an error on unsupported OCP: %v", err)
	}

	err := cl.Get(context.Background(), types.NamespacedName{Name: peerPodVAPName}, &admissionregv1.ValidatingAdmissionPolicy{})
	if !apierrors.IsNotFound(err) {
		t.Errorf("expected no policy to be created, got err=%v", err)
	}
}

func TestEnsurePeerPodVAPRemovesLeftoverPolicyOnUnsupportedOCP(t *testing.T) {
	// Defensive cleanup: if a leftover policy and binding ever exist while
	// the state is VAPSupportNo, the reconciler must remove them on the
	// next reconcile, not only at uninstall — otherwise a stale policy
	// lingers and can deny a changed controller identity.
	ctx := context.Background()
	leftoverPolicy := &admissionregv1.ValidatingAdmissionPolicy{
		ObjectMeta: metav1.ObjectMeta{Name: peerPodVAPName},
	}
	leftoverBinding := &admissionregv1.ValidatingAdmissionPolicyBinding{
		ObjectMeta: metav1.ObjectMeta{Name: peerPodVAPName},
	}

	r, cl := newVAPTestReconciler(t, VAPSupportNo, leftoverPolicy, leftoverBinding)

	if err := r.ensurePeerPodVAP(ctx); err != nil {
		t.Fatalf("ensurePeerPodVAP returned an error while removing a leftover policy: %v", err)
	}

	err := cl.Get(ctx, types.NamespacedName{Name: peerPodVAPName}, &admissionregv1.ValidatingAdmissionPolicy{})
	if !apierrors.IsNotFound(err) {
		t.Errorf("expected the leftover policy to be removed, got err=%v", err)
	}
	err = cl.Get(ctx, types.NamespacedName{Name: peerPodVAPName}, &admissionregv1.ValidatingAdmissionPolicyBinding{})
	if !apierrors.IsNotFound(err) {
		t.Errorf("expected the leftover binding to be removed, got err=%v", err)
	}
}

func TestEnsurePeerPodVAPRedetectsUnknownVersion(t *testing.T) {
	// A transient version-detection failure at startup leaves the state
	// Unknown; the reconcile must re-detect and enforce the policy once the
	// ClusterVersion is readable, instead of silently skipping forever.
	r, cl := newVAPTestReconciler(t, VAPSupportUnknown, clusterVersion(t, "4.22.2"))

	if err := r.ensurePeerPodVAP(context.Background()); err != nil {
		t.Fatalf("ensurePeerPodVAP returned an error on unknown version with a readable ClusterVersion: %v", err)
	}
	if r.VAPSupport != VAPSupportYes {
		t.Errorf("expected VAPSupport to resolve to VAPSupportYes, got %v", r.VAPSupport)
	}

	policy := &admissionregv1.ValidatingAdmissionPolicy{}
	if err := cl.Get(context.Background(), types.NamespacedName{Name: peerPodVAPName}, policy); err != nil {
		t.Fatalf("expected the policy to be created after re-detection: %v", err)
	}
}

func TestEnsurePeerPodVAPFailsClosedWhileVersionUnknown(t *testing.T) {
	// While the version is still undetectable (ClusterVersion unreadable),
	// the reconcile must fail closed with an error so the caller requeues
	// and peer pods are not deployed without the policy.
	r, cl := newVAPTestReconciler(t, VAPSupportUnknown) // no ClusterVersion object

	if err := r.ensurePeerPodVAP(context.Background()); err == nil {
		t.Fatal("expected an error while the OCP version is undetectable, so peer pods are not deployed without the policy")
	}
	if r.VAPSupport != VAPSupportUnknown {
		t.Errorf("expected the state to remain Unknown while detection fails, got %v", r.VAPSupport)
	}

	err := cl.Get(context.Background(), types.NamespacedName{Name: peerPodVAPName}, &admissionregv1.ValidatingAdmissionPolicy{})
	if !apierrors.IsNotFound(err) {
		t.Errorf("expected no policy to be created while detection fails, got err=%v", err)
	}
}

func TestEnsurePeerPodVAPSetsOwnerReference(t *testing.T) {
	// The controller owner reference to the KataConfig drives both the Owns
	// watch (drift correction) and GC cleanup when the KataConfig is
	// deleted; both managed objects must carry it.
	ctx := context.Background()

	r, cl := newVAPTestReconciler(t, VAPSupportYes)

	if err := r.ensurePeerPodVAP(ctx); err != nil {
		t.Fatalf("ensurePeerPodVAP returned an error: %v", err)
	}

	for _, obj := range []client.Object{
		&admissionregv1.ValidatingAdmissionPolicy{},
		&admissionregv1.ValidatingAdmissionPolicyBinding{},
	} {
		if err := cl.Get(ctx, types.NamespacedName{Name: peerPodVAPName}, obj); err != nil {
			t.Fatalf("expected %T to be created: %v", obj, err)
		}
		owner := metav1.GetControllerOf(obj)
		if owner == nil {
			t.Fatalf("expected %T to carry a controller owner reference to the KataConfig", obj)
		}
		if owner.Kind != "KataConfig" || owner.Name != "example-kataconfig" {
			t.Errorf("%T owner reference = %s/%s, want KataConfig/example-kataconfig", obj, owner.Kind, owner.Name)
		}
	}
}
