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
	"errors"
	"fmt"
	"time"

	"github.com/go-logr/logr"
	admissionregv1 "k8s.io/api/admissionregistration/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	k8sversion "k8s.io/apimachinery/pkg/util/version"
	"k8s.io/client-go/rest"
	"sigs.k8s.io/controller-runtime/pkg/builder"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/controller/controllerutil"
)

const peerPodVAPName = "osc-peerpod-require-controller-identity"

// IsVAPSupported reports whether the PeerPod admission policy is enforced
// on the given OCP version: >= 4.17. Below 4.17 the VAP API is not served.
// There is no upper bound: OLMv0 role aggregation (CVE-2026-133354) stays
// active on clusters that upgrade past 5.1 until an administrator applies
// the OLMConfig change, and an unneeded policy is harmless.
func IsVAPSupported(ocpVersion string) bool {
	v, err := k8sversion.ParseGeneric(ocpVersion)
	if err != nil {
		return false
	}
	return v.AtLeast(k8sversion.MajorMinor(4, 17))
}

// VAPSupportState tracks OCP version detection for the admission policy.
type VAPSupportState int

const (
	// VAPSupportUnknown means the OCP version has not been detected yet.
	VAPSupportUnknown VAPSupportState = iota
	// VAPSupportYes means the VAP API is available: the policy is created
	// and reconciled.
	VAPSupportYes
	// VAPSupportNo means the VAP API is not served (< 4.17): the policy is
	// not created and leftovers are removed.
	VAPSupportNo
)

// renderPeerPodVAP renders the policy and binding that restrict PeerPod
// writes to the operator's identities this cuts that path at the API server.
func renderPeerPodVAP() (*admissionregv1.ValidatingAdmissionPolicy, *admissionregv1.ValidatingAdmissionPolicyBinding) {
	failClosed := admissionregv1.Fail
	reason := metav1.StatusReasonForbidden

	policy := &admissionregv1.ValidatingAdmissionPolicy{
		ObjectMeta: metav1.ObjectMeta{Name: peerPodVAPName},
		Spec: admissionregv1.ValidatingAdmissionPolicySpec{
			FailurePolicy: &failClosed,
			MatchConstraints: &admissionregv1.MatchResources{
				ResourceRules: []admissionregv1.NamedRuleWithOperations{
					{
						RuleWithOperations: admissionregv1.RuleWithOperations{
							Rule: admissionregv1.Rule{
								APIGroups: []string{"confidentialcontainers.org"},
								// Add new APIVersions here if the PeerPod CRD grows one.
								APIVersions: []string{"v1alpha1"},
								Resources:   []string{"peerpods"},
							},
							Operations: []admissionregv1.OperationType{
								admissionregv1.Create,
								admissionregv1.Update,
							},
						},
					},
				},
			},
			Variables: []admissionregv1.Variable{
				{
					Name: "isOscController",
					Expression: fmt.Sprintf(
						"request.userInfo.username == %q",
						fmt.Sprintf("system:serviceaccount:%s:default", OperatorNamespace),
					),
				},
				{
					// nodes update is a cluster-privileged proxy for cluster
					// admin; every holder can author PeerPods.
					Name:       "isClusterAdmin",
					Expression: "authorizer.group('').resource('nodes').check('update').allowed()",
				},
				{
					// Spec-preserving updates are allowed for any identity:
					// the garbage collector maintains ownerReferences with
					// credentials that vary by cluster variant, and stuck
					// finalizers must be strippable on managed clusters
					// without cluster-admin. The CEL && short-circuits, so
					// oldObject is never dereferenced on CREATE.
					Name: "metadataOnlyUpdate",
					Expression: "request.operation == 'UPDATE' && " +
						"object.spec == oldObject.spec && " +
						"(has(object.metadata.labels) ? object.metadata.labels : {}) == (has(oldObject.metadata.labels) ? oldObject.metadata.labels : {}) && " +
						"(has(object.metadata.annotations) ? object.metadata.annotations : {}) == (has(oldObject.metadata.annotations) ? oldObject.metadata.annotations : {})",
				},
			},
			Validations: []admissionregv1.Validation{
				{
					Expression: "variables.isOscController || variables.isClusterAdmin || variables.metadataOnlyUpdate",
					Reason:     &reason,
					MessageExpression: `"Creating a PeerPod or changing its spec is restricted to ` +
						`the sandboxed-containers-operator controller and cluster ` +
						`administrators."`,
				},
			},
		},
	}

	binding := &admissionregv1.ValidatingAdmissionPolicyBinding{
		ObjectMeta: metav1.ObjectMeta{Name: peerPodVAPName},
		Spec: admissionregv1.ValidatingAdmissionPolicyBindingSpec{
			PolicyName: peerPodVAPName,
			ValidationActions: []admissionregv1.ValidationAction{
				admissionregv1.Deny,
				admissionregv1.Audit,
			},
		},
	}

	return policy, binding
}

// +kubebuilder:rbac:groups=admissionregistration.k8s.io,resources=validatingadmissionpolicies;validatingadmissionpolicybindings,verbs=create;list;watch
// +kubebuilder:rbac:groups=admissionregistration.k8s.io,resourceNames=osc-peerpod-require-controller-identity,resources=validatingadmissionpolicies;validatingadmissionpolicybindings,verbs=get;update;delete

// setupManagedVAPWatches enqueues the KataConfig on any change to the
// managed policy/binding (prompt drift correction on a quiet cluster)
func (r *KataConfigOpenShiftReconciler) setupManagedVAPWatches(b *builder.Builder) *builder.Builder {
	if r.VAPSupport != VAPSupportYes {
		return b
	}
	return b.
		Owns(&admissionregv1.ValidatingAdmissionPolicy{}).
		Owns(&admissionregv1.ValidatingAdmissionPolicyBinding{})
}

func (r *KataConfigOpenShiftReconciler) ensurePeerPodVAP(ctx context.Context) error {
	if r.VAPSupport == VAPSupportUnknown {
		ocpVersion, err := GetOpenshiftVersion(ctx, r.Client)
		if err != nil {
			return fmt.Errorf("detecting the OpenShift version to evaluate the PeerPod admission policy: %w", err)
		}
		if IsVAPSupported(ocpVersion) {
			r.VAPSupport = VAPSupportYes
		} else {
			r.VAPSupport = VAPSupportNo
			r.Log.Info("OCP version is outside the PeerPod admission policy enforcement window",
				"detectedVersion", ocpVersion)
		}
	}
	if r.VAPSupport == VAPSupportNo {
		// < 4.17: the API is not served, Delete is a no-op (NoMatchError).
		if err := deletePeerPodVAPObjects(ctx, r.Client); err != nil {
			return fmt.Errorf("removing the PeerPod admission policy on unsupported OCP: %w", err)
		}
		r.Log.Info("PeerPod admission policy is not enforced on this OCP version")
		return nil
	}

	policy, binding := renderPeerPodVAP()

	// Pre-existing objects without it are backfilled on the next reconcile.
	setOwner := func(obj client.Object) error {
		return controllerutil.SetControllerReference(r.kataConfig, obj, r.Scheme)
	}

	desiredPolicySpec := policy.Spec
	_, err := controllerutil.CreateOrUpdate(ctx, r.Client, policy, func() error {
		policy.Spec = desiredPolicySpec
		return setOwner(policy)
	})
	if err != nil {
		return fmt.Errorf("ensuring the PeerPod admission policy %s: %w", peerPodVAPName, err)
	}

	desiredBindingSpec := binding.Spec
	_, err = controllerutil.CreateOrUpdate(ctx, r.Client, binding, func() error {
		binding.Spec = desiredBindingSpec
		return setOwner(binding)
	})
	if err != nil {
		return fmt.Errorf("ensuring the PeerPod admission policy binding %s: %w", peerPodVAPName, err)
	}

	return nil
}

// deletePeerPodVAPObjects removes the managed objects. Used on the VAPSupportNo
// path so leftovers are cleaned at reconcile time, not only at uninstall.
func deletePeerPodVAPObjects(ctx context.Context, cl client.Client) error {
	objs := []client.Object{
		&admissionregv1.ValidatingAdmissionPolicyBinding{ObjectMeta: metav1.ObjectMeta{Name: peerPodVAPName}},
		&admissionregv1.ValidatingAdmissionPolicy{ObjectMeta: metav1.ObjectMeta{Name: peerPodVAPName}},
	}
	var errs []error
	for _, obj := range objs {
		if err := cl.Delete(ctx, obj); err != nil &&
			!apierrors.IsNotFound(err) && !meta.IsNoMatchError(err) {
			errs = append(errs, fmt.Errorf("deleting %s %s: %w",
				obj.GetObjectKind().GroupVersionKind().Kind, peerPodVAPName, err))
		}
	}
	return errors.Join(errs...)
}

// CleanupPeerPodVAPOnUninstall removes the policy and binding on operator
// uninstall. Covers the case where operator is uninstalled but kataConfig is retained.
func CleanupPeerPodVAPOnUninstall(cfg *rest.Config, scheme *runtime.Scheme, namespace, csvPrefix, deploymentName string, log logr.Logger) error {
	// POD_NAMESPACE is unset outside a pod; an empty namespace would
	// silently skip the cleanup.
	if namespace == "" {
		namespace = OperatorNamespace
	}

	cl, err := client.New(cfg, client.Options{Scheme: scheme})
	if err != nil {
		return fmt.Errorf("creating client: %w", err)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	uninstalling, err := operatorUninstallInProgress(ctx, cl, namespace, csvPrefix, deploymentName)
	if err != nil {
		return err
	}
	if !uninstalling {
		return nil
	}

	log.Info("Operator is being uninstalled, removing the PeerPod admission policy")

	objs := []client.Object{
		&admissionregv1.ValidatingAdmissionPolicyBinding{ObjectMeta: metav1.ObjectMeta{Name: peerPodVAPName}},
		&admissionregv1.ValidatingAdmissionPolicy{ObjectMeta: metav1.ObjectMeta{Name: peerPodVAPName}},
	}
	var errs []error
	for _, obj := range objs {
		if err := cl.Delete(ctx, obj); err != nil && !apierrors.IsNotFound(err) {
			errs = append(errs, fmt.Errorf("deleting %s %s: %w", obj.GetObjectKind().GroupVersionKind().Kind, peerPodVAPName, err))
		}
	}
	return errors.Join(errs...)
}
