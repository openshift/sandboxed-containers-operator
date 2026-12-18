package kata

import (
	"context"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/onsi/ginkgo/v2"
	o "github.com/onsi/gomega"
	"k8s.io/apimachinery/pkg/util/version"
	"k8s.io/apimachinery/pkg/util/wait"
)

// e2e coverage for the PeerPod admission policy (the CVE-2026-133354
// delivery cut). OSC-side lifecycle only: not gated behind
// KATA_E2E_CAA_REGISTRY.
const (
	vapPolicyName = "osc-peerpod-require-controller-identity"
	vapTimeout    = 10 * time.Minute
)

// vapSkippedMsg is the assertion message for the specs that verify the
// intentional production skip on clusters where the VAP API is not served.
const vapSkippedMsg = "on OCP < 4.17 the operator must not enforce the policy; reconcile-time cleanup removes any leftover"

var _ = ginkgo.Describe("[sig-kata] PeerPod admission policy", ginkgo.Serial, func() {
	defer ginkgo.GinkgoRecover()

	oc := NewOC("vap")

	kataconfig := KataconfigDescription{
		name:             "example-kataconfig",
		runtimeClassName: "kata",
		enablePeerPods:   false,
	}

	testrun := TestRunDescription{
		checked:          false,
		runtimeClassName: kataconfig.runtimeClassName,
		enablePeerPods:   kataconfig.enablePeerPods,
		workloadImage:    "ghcr.io/nginxinc/nginx-unprivileged:alpine@sha256:e234d4f7e346c098f7b22245690372382aded5be988611eb2c53ae62231eece7",
		workloadToTest:   "kata",
	}

	// vapEnforced reports whether the production enforcement window applies
	// to this cluster (see vapEnforcedOnCluster); computed in BeforeEach.
	vapEnforced := false

	ginkgo.BeforeEach(func() {
		vctx, vcancel := context.WithTimeout(context.Background(), vapTimeout)
		defer vcancel()

		var err error
		vapEnforced, err = vapEnforcedOnCluster(vctx, oc)
		o.Expect(err).NotTo(o.HaveOccurred(), fmt.Sprintf("failed to detect the OCP version for the VAP enforcement window: %v", err))

		if testrun.checked {
			return
		}

		configmapExists, err := getTestRunConfigmap(oc, &testrun, testrunConfigmapNs, testrunConfigmapName)
		o.Expect(err).NotTo(o.HaveOccurred(), fmt.Sprintf("failed reading the osc-config configmap: %v", err))
		if configmapExists {
			kataconfig.runtimeClassName = testrun.runtimeClassName
			kataconfig.enablePeerPods = testrun.enablePeerPods
		} else {
			Logf("No osc-config configmap found, using defaults")
		}

		err = checkKataconfigIsCreated(oc, kataconfig.name)
		o.Expect(err).NotTo(o.HaveOccurred(), fmt.Sprintf("Precondition failed: %v", err))

		testrun.checked = true
		Logf("Suite setup complete: peerpods=%v, workload=%v",
			testrun.enablePeerPods, testrun.workloadToTest)
	})

	ginkgo.It("C00420-policy drift: an edit is restored on the next reconcile [Serial]", func() {
		if !testrun.enablePeerPods {
			ginkgo.Skip("Test supported only with peer-pods")
		}

		ctx, cancel := context.WithTimeout(context.Background(), vapTimeout)
		defer cancel()

		if !vapEnforced {
			ginkgo.By("OCP version outside the VAP enforcement window: expecting the production skip")
			expectNoManagedVAP(ctx, oc, vapSkippedMsg)
			return
		}

		ginkgo.By("Verifying the policy exists and is enforced")
		o.Expect(vapExists(ctx, oc)).To(o.BeTrue(), "expected the admission policy to exist with peer pods enabled")
		o.Expect(vapField(ctx, oc, "spec.failurePolicy")).To(o.Equal("Fail"),
			"expected failurePolicy=Fail on the admission policy before the drift edit")

		ginkgo.By("Editing the policy (weakening failurePolicy to Ignore)")
		// Safety net: restore fail-closed state if the drift poll below
		// times out; a no-op when the operator already restored it.
		ginkgo.DeferCleanup(func() error {
			cctx, ccancel := context.WithTimeout(context.Background(), vapTimeout)
			defer ccancel()
			_, derr := oc.AsAdmin().WithoutNamespace().Run("patch").Args(
				"validatingadmissionpolicy", vapPolicyName,
				"--type=merge", `-p={"spec":{"failurePolicy":"Fail"}}`,
			).OutputContext(cctx)
			return derr
		})
		// Assert on the patch response: a follow-up GET races drift correction.
		drifted, err := oc.AsAdmin().WithoutNamespace().Run("patch").Args(
			"validatingadmissionpolicy", vapPolicyName,
			"--type=merge", `-p={"spec":{"failurePolicy":"Ignore"}}`,
			"-o=jsonpath={.spec.failurePolicy}",
		).OutputContext(ctx)
		o.Expect(err).NotTo(o.HaveOccurred(), "failed to edit the policy")
		o.Expect(drifted).To(o.Equal("Ignore"), "expected the edit to take effect")

		ginkgo.By("Waiting for the operator to restore the policy")
		err = wait.PollUntilContextTimeout(ctx, 10*time.Second, vapTimeout, true,
			func(ctx context.Context) (bool, error) {
				val, qerr := vapFieldErr(ctx, oc, "spec.failurePolicy")
				if qerr != nil {
					Logf("transient query error, retrying: %v", qerr)
					return false, nil
				}
				if val != "Fail" {
					Logf("waiting for drift restoration (failurePolicy=%q)", val)
					return false, nil
				}
				return true, nil
			})
		o.Expect(err).NotTo(o.HaveOccurred(),
			"the policy edit was not restored; the Owns watch or reconcile is not correcting drift")
	})

	ginkgo.It("C00421-operator restart: policy survives and drift correction still works [Serial]", func() {
		if !testrun.enablePeerPods {
			ginkgo.Skip("Test supported only with peer-pods")
		}

		ctx, cancel := context.WithTimeout(context.Background(), vapTimeout)
		defer cancel()

		if !vapEnforced {
			ginkgo.By("OCP version outside the VAP enforcement window: expecting the production skip")
			expectNoManagedVAP(ctx, oc, vapSkippedMsg)
			return
		}

		// Not split into restart-survival and drift-correction Its: the drift
		// check is only meaningful on the replacement pod, so it requires the
		// restart in the same It.
		ginkgo.By("Verifying the policy exists before the restart")
		o.Expect(vapExists(ctx, oc)).To(o.BeTrue(),
			"expected the admission policy to exist before the operator restart")

		ginkgo.By("Restarting the operator (pod deletion, not uninstall)")
		err := restartOperatorPod(oc)
		o.Expect(err).NotTo(o.HaveOccurred(), fmt.Sprintf("failed to restart the operator: %v", err))

		ginkgo.By("Verifying the policy survived the restart unchanged")
		o.Expect(vapExists(ctx, oc)).To(o.BeTrue(), "the policy is cluster state and must survive an operator restart")
		o.Expect(vapField(ctx, oc, "spec.failurePolicy")).To(o.Equal("Fail"),
			"expected failurePolicy=Fail on the admission policy after the operator restart")

		ginkgo.By("Verifying drift correction works after the restart")
		ginkgo.DeferCleanup(func() error {
			cctx, ccancel := context.WithTimeout(context.Background(), vapTimeout)
			defer ccancel()
			_, derr := oc.AsAdmin().WithoutNamespace().Run("patch").Args(
				"validatingadmissionpolicy", vapPolicyName,
				"--type=merge", `-p={"spec":{"failurePolicy":"Fail"}}`,
			).OutputContext(cctx)
			return derr
		})
		_, err = oc.AsAdmin().WithoutNamespace().Run("patch").Args(
			"validatingadmissionpolicy", vapPolicyName,
			"--type=merge", `-p={"spec":{"failurePolicy":"Ignore"}}`,
		).OutputContext(ctx)
		o.Expect(err).NotTo(o.HaveOccurred(), "failed to edit the policy after the operator restart")
		err = wait.PollUntilContextTimeout(ctx, 10*time.Second, vapTimeout, true,
			func(ctx context.Context) (bool, error) {
				val, qerr := vapFieldErr(ctx, oc, "spec.failurePolicy")
				if qerr != nil {
					return false, nil
				}
				return val == "Fail", nil
			})
		o.Expect(err).NotTo(o.HaveOccurred(), "drift correction did not work after operator restart")
	})

	ginkgo.It("C00422-kata without peer pods: no policy [Serial]", func() {
		if testrun.enablePeerPods {
			ginkgo.Skip("Test supported only without peer-pods (kata mode)")
		}

		ctx, cancel := context.WithTimeout(context.Background(), vapTimeout)
		defer cancel()

		ginkgo.By("Verifying the policy does not exist on a plain-kata cluster")
		// Kata lane only: peer pods was never enabled here. A disable alone
		// does not imply absence — the policy survives it (C00423).
		expectNoManagedVAP(ctx, oc,
			"the admission policy must not exist when peer pods was never enabled; operator install alone must not create it")
	})

	ginkgo.It("C00423-disable peer pods: policy remains (documented behavior) [Serial]", func() {
		if !testrun.enablePeerPods {
			ginkgo.Skip("Test supported only with peer-pods")
		}

		ctx, cancel := context.WithTimeout(context.Background(), vapTimeout)
		defer cancel()

		if !vapEnforced {
			ginkgo.By("OCP version outside the VAP enforcement window: expecting the production skip")
			expectNoManagedVAP(ctx, oc, vapSkippedMsg)
			return
		}

		// Not split into disable and re-enable Its: the re-enable must always
		// run, or the lane is left with peer pods disabled and every later
		// peer-pods spec fails for the wrong reason.
		ginkgo.By("Verifying the policy exists with peer pods enabled")
		o.Expect(vapExists(ctx, oc)).To(o.BeTrue(),
			"expected the admission policy to exist with peer pods enabled")

		ginkgo.By("Requiring the CredentialsRequest to exist before disabling")
		// The settle signal below waits for its disappearance; without this
		// precondition the poll would pass vacuously.
		err := wait.PollUntilContextTimeout(ctx, 15*time.Second, vapTimeout, true,
			func(ctx context.Context) (bool, error) {
				out, crErr := oc.AsAdmin().WithoutNamespace().Run("get").Args(
					"credentialsrequests", "-n", "openshift-cloud-credential-operator",
					"-o=name",
				).OutputContext(ctx)
				if crErr != nil {
					return false, nil
				}
				return strings.Contains(out, "openshift-sandboxed-containers-"), nil
			})
		o.Expect(err).NotTo(o.HaveOccurred(),
			"no openshift-sandboxed-containers- CredentialsRequest exists with peer pods enabled; the settle signal below would be vacuous")

		restored := false
		// Safety net: restore peer pods even if the disable patch or any
		// later step fails; skips the redundant second restore when the
		// in-body restore already succeeded.
		ginkgo.DeferCleanup(func() error {
			if restored {
				return nil
			}
			if err := restorePeerPods(oc, kataconfig.name); err != nil {
				return fmt.Errorf("restoring peer pods after the disable test: %w", err)
			}
			return nil
		})

		ginkgo.By("Disabling peer pods on the KataConfig")
		_, err = oc.AsAdmin().WithoutNamespace().Run("patch").Args(
			"kataconfig", kataconfig.name, "--type=merge",
			`-p={"spec":{"enablePeerPods":false}}`,
		).OutputContext(ctx)
		o.Expect(err).NotTo(o.HaveOccurred(), "failed to disable peer pods")

		ginkgo.By("Waiting for the disable reconcile to settle")
		// OSC BUG: the toggle does not delete the CAA DaemonSet
		// (disablePeerPods is wired to KataConfig deletion only), so
		// settle on the CredentialsRequest deletion instead — the one
		// observable toggle effect.
		err = wait.PollUntilContextTimeout(ctx, 15*time.Second, vapTimeout, true,
			func(ctx context.Context) (bool, error) {
				out, crErr := oc.AsAdmin().WithoutNamespace().Run("get").Args(
					"credentialsrequests", "-n", "openshift-cloud-credential-operator",
					"-o=name",
				).OutputContext(ctx)
				if crErr != nil {
					return false, nil
				}
				return !strings.Contains(out, "openshift-sandboxed-containers-"), nil
			})
		o.Expect(err).NotTo(o.HaveOccurred(), "the CredentialsRequest was not deleted after disabling peer pods")

		// The credentials controller deletes peer-pods-secret together with
		// the CredentialsRequest; a bounce before this point races a
		// half-torn-down state.
		err = wait.PollUntilContextTimeout(ctx, 15*time.Second, vapTimeout, true,
			func(ctx context.Context) (bool, error) {
				out, secErr := oc.AsAdmin().WithoutNamespace().Run("get").Args(
					"secret", "peer-pods-secret", "-n", opNamespace,
					"--ignore-not-found",
				).OutputContext(ctx)
				if secErr != nil {
					return false, nil
				}
				return strings.TrimSpace(out) == "", nil
			})
		o.Expect(err).NotTo(o.HaveOccurred(), "peer-pods-secret was not deleted after disabling peer pods")

		ginkgo.By("Verifying the policy remains after disabling peer pods")
		o.Expect(vapExists(ctx, oc)).To(o.BeTrue(),
			"the policy is owned by the KataConfig and must remain until the KataConfig is deleted")

		ginkgo.By("Re-enabling peer pods and restoring a working CAA daemon")
		err = restorePeerPods(oc, kataconfig.name)
		o.Expect(err).NotTo(o.HaveOccurred(),
			"failed to restore peer pods after the disable test")
		restored = true

		ginkgo.By("Verifying the policy is present and enforced after re-enabling")
		o.Expect(vapExists(ctx, oc)).To(o.BeTrue(),
			"expected the admission policy to exist after re-enabling peer pods")
		o.Expect(vapField(ctx, oc, "spec.failurePolicy")).To(o.Equal("Fail"),
			"expected failurePolicy=Fail on the admission policy after re-enabling peer pods")
	})

	ginkgo.It("C00424-exactly one policy and one binding exist [Serial]", func() {
		if !testrun.enablePeerPods {
			ginkgo.Skip("Test supported only with peer-pods")
		}

		ctx, cancel := context.WithTimeout(context.Background(), vapTimeout)
		defer cancel()

		if !vapEnforced {
			ginkgo.By("OCP version outside the VAP enforcement window: expecting the production skip")
			expectNoManagedVAP(ctx, oc, vapSkippedMsg)
			return
		}

		ginkgo.By("Counting the managed policy and binding")
		o.Expect(countNamed(ctx, oc, "validatingadmissionpolicy", vapPolicyName)).To(o.Equal(1),
			"there must be exactly one admission policy; duplicates would mean the reconciler created extra copies")
		o.Expect(countNamed(ctx, oc, "validatingadmissionpolicybinding", vapPolicyName)).To(o.Equal(1),
			"there must be exactly one admission policy binding")
	})

	ginkgo.It("C00426-tenant denial: namespace editor cannot create a PeerPod [Serial]", func() {
		if !testrun.enablePeerPods {
			ginkgo.Skip("Test supported only with peer-pods")
		}

		ctx, cancel := context.WithTimeout(context.Background(), vapTimeout)
		defer cancel()

		if !vapEnforced {
			ginkgo.By("OCP version outside the VAP enforcement window: expecting the production skip")
			expectNoManagedVAP(ctx, oc, vapSkippedMsg)
			return
		}

		ns := "osc-e2e-vap-deny"
		tenant := "system:serviceaccount:" + ns + ":tenant-editor"

		ginkgo.By("Creating a test namespace with a tenant editor")
		_, err := oc.AsAdmin().WithoutNamespace().Run("create").Args("namespace", ns).OutputContext(ctx)
		o.Expect(err).NotTo(o.HaveOccurred(), "failed to create the test namespace")
		ginkgo.DeferCleanup(func() error {
			cctx, ccancel := context.WithTimeout(context.Background(), vapTimeout)
			defer ccancel()
			_, derr := oc.AsAdmin().WithoutNamespace().Run("delete").Args("namespace", ns, "--ignore-not-found=true").OutputContext(cctx)
			return derr
		})

		// Bind the built-in edit ClusterRole (the CVE delivery path) plus an
		// explicit writer Role so the request always passes RBAC and reaches
		// the admission policy, even where OLM role aggregation is off.
		_, err = oc.AsAdmin().WithoutNamespace().Run("create").Args(
			"rolebinding", "tenant-edit", "-n", ns,
			"--clusterrole=edit", "--serviceaccount="+ns+":tenant-editor",
		).OutputContext(ctx)
		o.Expect(err).NotTo(o.HaveOccurred(), "failed to bind the edit ClusterRole")
		_, err = oc.AsAdmin().WithoutNamespace().Run("create").Args(
			"role", "tenant-peerpod-writer", "-n", ns,
			"--verb=create,update,patch,get", "--resource=peerpods.confidentialcontainers.org",
		).OutputContext(ctx)
		o.Expect(err).NotTo(o.HaveOccurred(), "failed to create the writer Role")
		_, err = oc.AsAdmin().WithoutNamespace().Run("create").Args(
			"rolebinding", "tenant-peerpod-writer", "-n", ns,
			"--role=tenant-peerpod-writer", "--serviceaccount="+ns+":tenant-editor",
		).OutputContext(ctx)
		o.Expect(err).NotTo(o.HaveOccurred(), "failed to bind the writer Role")

		ginkgo.By("Attempting a PeerPod create as the tenant editor")
		manifest := setConfigFilePath("vap-tenant-peerpod.yaml", ns)
		err = createConfigFileFromTemplate(map[string]interface{}{
			"name":       "tenant-peerpod",
			"namespace":  ns,
			"instanceID": "i-0e2etest",
		}, getTemplatePath("peerPodTemplate.go.tmpl"), manifest)
		o.Expect(err).NotTo(o.HaveOccurred(), "failed to render the PeerPod manifest")

		_, err = oc.AsAdmin().WithoutNamespace().Run("create").Args(
			"-f", manifest, "--as="+tenant, "--as-group=system:authenticated",
		).OutputContext(ctx)
		o.Expect(err).To(o.HaveOccurred(), "a namespace editor must not be able to create a PeerPod")
		o.Expect(err.Error()).To(o.ContainSubstring("Forbidden"),
			"the denial must be a Forbidden error")
		o.Expect(err.Error()).To(o.ContainSubstring(vapPolicyName),
			"the denial must come from the admission policy, not RBAC")

		ginkgo.By("Verifying the denied PeerPod was never persisted")
		out, err := oc.AsAdmin().WithoutNamespace().Run("get").Args(
			"peerpod", "tenant-peerpod", "-n", ns, "--ignore-not-found",
		).OutputContext(ctx)
		o.Expect(err).NotTo(o.HaveOccurred(), "failed to query the denied PeerPod")
		o.Expect(strings.TrimSpace(out)).To(o.BeEmpty(), "a denied create must not persist the PeerPod")
	})

})

// vapEnforcedOnCluster mirrors controllers.IsVAPSupported: the OCP version
// must be >= 4.17. Duplicated because the e2e module cannot import the
// controllers package — keep in sync.
func vapEnforcedOnCluster(ctx context.Context, oc *CLI) (bool, error) {
	out, err := oc.AsAdmin().WithoutNamespace().Run("get").Args(
		"clusterversion", "version", `-o=jsonpath={.status.desired.version}`,
	).OutputContext(ctx)
	if err != nil {
		return false, fmt.Errorf("reading the cluster version: %w", err)
	}
	v, err := version.ParseGeneric(strings.TrimSpace(out))
	if err != nil {
		return false, fmt.Errorf("parsing the cluster version %q: %w", out, err)
	}
	return v.AtLeast(version.MajorMinor(4, 17)), nil
}

// expectNoManagedVAP asserts no managed policy exists, tolerating an
// unserved API (pre-4.17): if the type is absent from discovery, no
// policy can exist.
func expectNoManagedVAP(ctx context.Context, oc *CLI, reason string) {
	out, err := oc.AsAdmin().WithoutNamespace().Run("api-resources").Args(
		"--api-group=admissionregistration.k8s.io", "--no-headers", "-o=name",
	).OutputContext(ctx)
	o.Expect(err).NotTo(o.HaveOccurred(), "failed to query API discovery for admissionregistration.k8s.io")
	if !strings.Contains(out, "validatingadmissionpolicies") {
		Logf("ValidatingAdmissionPolicy API is not served on this cluster: no policy can exist")
		return
	}
	o.Expect(vapExists(ctx, oc)).To(o.BeFalse(), reason)
}

// vapExists reports whether the managed policy is present. With
// --ignore-not-found an absent policy is a successful empty result, so
// presence is decided by the output; a failed query fails the test
// instead of reading as "absent".
func vapExists(ctx context.Context, oc *CLI) bool {
	out, err := oc.AsAdmin().WithoutNamespace().Run("get").Args(
		"validatingadmissionpolicy", vapPolicyName, "--ignore-not-found",
	).OutputContext(ctx)
	o.Expect(err).NotTo(o.HaveOccurred(), "failed to query the admission policy")
	return strings.TrimSpace(out) != ""
}

// vapFieldErr reads a jsonpath field from the managed policy, returning
// the value and any query error. Use in poll callbacks where a transient
// failure should trigger a retry instead of aborting the test.
func vapFieldErr(ctx context.Context, oc *CLI, field string) (string, error) {
	out, err := oc.AsAdmin().WithoutNamespace().Run("get").Args(
		"validatingadmissionpolicy", vapPolicyName,
		"-o=jsonpath={."+field+"}",
	).OutputContext(ctx)
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(out), nil
}

// vapField is a one-shot assertion wrapper around vapFieldErr; it fails
// the test on error.
func vapField(ctx context.Context, oc *CLI, field string) string {
	val, err := vapFieldErr(ctx, oc, field)
	o.Expect(err).NotTo(o.HaveOccurred(), "failed to query the admission policy field "+field)
	return val
}

// countNamed counts objects of the given resource type with the given name.
func countNamed(ctx context.Context, oc *CLI, resource, name string) int {
	out, err := oc.AsAdmin().WithoutNamespace().Run("get").Args(
		resource, "--no-headers", "--ignore-not-found",
	).OutputContext(ctx)
	o.Expect(err).NotTo(o.HaveOccurred(), "failed to query "+resource)
	count := 0
	for _, line := range strings.Split(out, "\n") {
		if strings.HasPrefix(strings.TrimSpace(line), name+" ") {
			count++
		}
	}
	return count
}

// restorePeerPods re-enables peer pods and restores a working CAA daemon;
// used in-body by C00423 and registered as its DeferCleanup safety net.
//
// The re-enable rotates peer-pods-secret, but the CAA daemon reads it only
// at container start and OSC does not delete the DaemonSet on the toggle
// (known OSC bug: disablePeerPods is wired to KataConfig deletion only).
// A surviving daemon therefore presents revoked credentials (AWS 401 on
// every pod VM creation); the bounce forces a replacement onto the fresh
// secret. Creates its own context: DeferCleanup runs after the spec
// context is cancelled.
func restorePeerPods(oc *CLI, kataConfigName string) error {
	ctx, cancel := context.WithTimeout(context.Background(), vapTimeout)
	defer cancel()

	// Capture the pre-enable secret UID: the rotation signal is a DIFFERENT,
	// non-empty UID. Waiting for mere existence would pass instantly while
	// the old revoked secret is still there (e.g. when the disable never
	// settled), and the bounce would land on stale credentials.
	oldUID, err := oc.AsAdmin().WithoutNamespace().Run("get").Args(
		"secret", "peer-pods-secret", "-n", opNamespace,
		"--ignore-not-found", `-o=jsonpath={.metadata.uid}`,
	).OutputContext(ctx)
	if err != nil {
		return fmt.Errorf("reading the peer-pods-secret UID before re-enabling: %w", err)
	}
	oldUID = strings.TrimSpace(oldUID)

	_, err = oc.AsAdmin().WithoutNamespace().Run("patch").Args(
		"kataconfig", kataConfigName, "--type=merge",
		`-p={"spec":{"enablePeerPods":true}}`,
	).OutputContext(ctx)
	if err != nil {
		return fmt.Errorf("re-enabling peer pods: %w", err)
	}

	// Wait for the rotated secret before bouncing the daemon: a replacement
	// started too early reads the old (revoked) credentials.
	if err := wait.PollUntilContextTimeout(ctx, 15*time.Second, vapTimeout, true,
		func(ctx context.Context) (bool, error) {
			out, secErr := oc.AsAdmin().WithoutNamespace().Run("get").Args(
				"secret", "peer-pods-secret", "-n", opNamespace,
				"--ignore-not-found", `-o=jsonpath={.metadata.uid}`,
			).OutputContext(ctx)
			if secErr != nil {
				return false, nil
			}
			uid := strings.TrimSpace(out)
			return uid != "" && uid != oldUID, nil
		}); err != nil {
		return fmt.Errorf("waiting for a rotated peer-pods-secret (UID change from %q) after re-enabling peer pods: %w", oldUID, err)
	}

	// Bounce: force the daemon to restart onto the current credentials.
	_, err = oc.AsAdmin().WithoutNamespace().Run("delete").Args(
		"pods", "-n", opNamespace, "-l", "name="+caaDaemonSetName,
	).OutputContext(ctx)
	if err != nil {
		return fmt.Errorf("deleting the %s daemon pod: %w", caaDaemonSetName, err)
	}

	// A pod without a Ready condition is omitted by the jsonpath below, so
	// a partial all-True result would read as success; require the full
	// replacement set.
	desiredRaw, derr := oc.AsAdmin().WithoutNamespace().Run("get").Args(
		"daemonset", caaDaemonSetName, "-n", opNamespace,
		"-o=jsonpath={.status.desiredNumberScheduled}",
	).OutputContext(ctx)
	if derr != nil {
		return fmt.Errorf("reading the %s expected pod count: %w", caaDaemonSetName, derr)
	}
	desired, convErr := strconv.Atoi(strings.TrimSpace(desiredRaw))
	if convErr != nil || desired < 1 {
		return fmt.Errorf("unexpected expected pod count %q for %s", desiredRaw, caaDaemonSetName)
	}

	if err := wait.PollUntilContextTimeout(ctx, 15*time.Second, vapTimeout, true,
		func(ctx context.Context) (bool, error) {
			out, podErr := oc.AsAdmin().WithoutNamespace().Run("get").Args(
				"pods", "-n", opNamespace, "-l", "name="+caaDaemonSetName,
				`-o=jsonpath={.items[*].status.conditions[?(@.type=="Ready")].status}`,
			).OutputContext(ctx)
			if podErr != nil {
				return false, nil
			}
			ready := strings.Fields(out)
			if len(ready) != desired {
				return false, nil
			}
			for _, r := range ready {
				if r != "True" {
					return false, nil
				}
			}
			return true, nil
		}); err != nil {
		return fmt.Errorf("waiting for the %s daemon pod to become ready after the restart: %w", caaDaemonSetName, err)
	}
	return nil
}

// restartOperatorPod deletes the controller-manager pod and waits for a
// fresh, running replacement (a restart, not an uninstall: the Deployment
// recreates the pod immediately).
func restartOperatorPod(oc *CLI) error {
	// The timeout context spans the pod deletion too: an unbounded oc
	// command would outlive the restart timeout if the API server hangs.
	ctx, cancel := context.WithTimeout(context.Background(), vapTimeout)
	defer cancel()

	_, err := oc.AsAdmin().WithoutNamespace().Run("delete").Args(
		"pods", "-n", opNamespace, "-l", "control-plane=controller-manager",
	).OutputContext(ctx)
	if err != nil {
		return fmt.Errorf("deleting the controller-manager pod: %w", err)
	}

	return wait.PollUntilContextTimeout(ctx, 10*time.Second, vapTimeout, true,
		func(ctx context.Context) (bool, error) {
			out, getErr := oc.AsAdmin().WithoutNamespace().Run("get").Args(
				"pods", "-n", opNamespace, "-l", "control-plane=controller-manager",
				"-o=jsonpath={.items[*].status.phase}",
			).OutputContext(ctx)
			if getErr != nil || out == "" {
				return false, nil
			}
			// All pods must be Running again.
			for _, p := range strings.Fields(out) {
				if p != "Running" {
					return false, nil
				}
			}
			return true, nil
		})
}
