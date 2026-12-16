package kata

import (
	"context"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/onsi/ginkgo/v2"
	o "github.com/onsi/gomega"
	"github.com/tidwall/gjson"
	"k8s.io/apimachinery/pkg/util/wait"
)

// The peerpods-registry ConfigMap (see the CAA CVE-2026-133354 fix) is
// created by the cloud-api-adaptor daemon in the operator namespace and
// records instanceID -> PeerPod CR UID for every VM the daemon creates. The
// reconciler only deletes a cloud instance when the CR's own UID matches the
// recorded entry, so the registry must be readable and correct across CAA
// restarts: the daemon's in-memory state (podToPP) is lost on restart, and
// cleanup then has to succeed through the reconciler path (GC sets
// deletionTimestamp on the PeerPod, the reconciler authorizes against the
// registry, deletes the instance, forgets the entry and clears the
// finalizer). The operator-shipped admission policy does not guard DELETE,
// so it cannot interfere with this flow.
const peerPodsRegistryName = "peerpods-registry"

var _ = ginkgo.Describe("[sig-kata] PeerPod cleanup", ginkgo.Serial, func() {
	defer ginkgo.GinkgoRecover()

	oc := NewOC("peerpod-cleanup")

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
		workloadMessage:  "Welcome to nginx!",
		workloadToTest:   "kata",
	}

	ginkgo.BeforeEach(func() {
		if testrun.checked {
			return
		}

		configmapExists, err := getTestRunConfigmap(oc, &testrun, testrunConfigmapNs, testrunConfigmapName)
		// A missing ConfigMap is an expected fallback (getTestRunConfigmap
		// returns false with a nil error then); any other read failure must
		// fail the test, or the default workload silently stays "kata" and
		// the peer-pod tests skip as if the cluster were not configured.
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

	ginkgo.It("C00410-peer pod cleanup survives a CAA restart [Serial]", func() {
		// The registry behavior under test (instanceID -> CR UID recording
		// in peerpods-registry) comes from the CAA-side fix; OSC carries it
		// through the cloud-api-adaptor submodule pin. Skip until the
		// submodule is bumped to a CAA build containing the fix. Set
		// KATA_E2E_CAA_REGISTRY=1 to run against a test build that already
		// has it (e.g. a locally built operator image with the submodule
		// pointing at the fix branch).
		if os.Getenv("KATA_E2E_CAA_REGISTRY") == "" {
			ginkgo.Skip("skipped until the CAA registry fix is in the vendored cloud-api-adaptor submodule (set KATA_E2E_CAA_REGISTRY=1 to run against a build that has it)")
		}
		if testrun.workloadToTest != "peer-pods" {
			ginkgo.Skip("Test supported only with peer-pods")
		}

		ginkgo.By("Deploying a peer pod workload")
		pod := NewPodDescription(&testrun, "pp-cleanup-restart")
		err := createKataPodFromDescription(oc, pod)
		o.Expect(err).NotTo(o.HaveOccurred(), fmt.Sprintf("failed to create peer pod: %v", err))
		ginkgo.DeferCleanup(func() error {
			cctx, ccancel := context.WithTimeout(context.Background(), 5*time.Minute)
			defer ccancel()
			_, derr := oc.AsAdmin().WithoutNamespace().Run("delete").Args(
				"pod", pod.name, "-n", pod.namespace, "--ignore-not-found=true",
			).OutputContext(cctx)
			return derr
		})

		err = waitForPodPhase(oc, pod.namespace, pod.name, "Running", 5*time.Minute)
		o.Expect(err).NotTo(o.HaveOccurred(), fmt.Sprintf("peer pod did not run: %v", err))

		ginkgo.By("Reading the PeerPod CR and its registry entry")
		peerPodName, instanceID, err := waitForPeerPodCR(oc, pod.namespace, 5*time.Minute)
		o.Expect(err).NotTo(o.HaveOccurred(), fmt.Sprintf("no PeerPod CR was created for pod %s: %v", pod.name, err))
		Logf("PeerPod %s records instance %s", peerPodName, instanceID)

		err = waitForRegistryEntry(oc, instanceID, true, 5*time.Minute)
		o.Expect(err).NotTo(o.HaveOccurred(), fmt.Sprintf("registry entry for instance %s not found: %v", instanceID, err))

		ginkgo.By("Restarting the CAA daemon")
		err = restartCAADaemon(oc, 10*time.Minute)
		o.Expect(err).NotTo(o.HaveOccurred(), fmt.Sprintf("failed to restart the CAA daemon: %v", err))

		ginkgo.By("Deleting the peer pod workload")
		deleted := deleteKataResource(oc, "pod", pod.namespace, pod.name)
		o.Expect(deleted).To(o.BeTrue(), "peer pod was not deleted")

		ginkgo.By("Verifying the PeerPod CR is fully removed (reconciler-authorized cleanup)")
		// The daemon lost its in-memory podToPP map in the restart, so the
		// finalizer can only be cleared by the reconciler's registry-checked
		// deletion branch. A CR stuck in Terminating means the registry
		// authorization refused (CAA-side registry fix).
		err = waitForPeerPodRemoved(oc, pod.namespace, peerPodName, podDeleteTimeout*time.Second)
		o.Expect(err).NotTo(o.HaveOccurred(), fmt.Sprintf(
			"PeerPod CR %s was not removed after CAA restart; cleanup is stuck. Check: (a) the peerpods-registry entry for instance %s, (b) operator logs for a registry refusal. Error: %v",
			peerPodName, instanceID, err))

		ginkgo.By("Verifying the registry entry was forgotten (the instance deletion succeeded)")
		// The entry is removed only after provider.DeleteInstance succeeded,
		// so its absence is the in-cluster proxy for "the VM is gone".
		err = waitForRegistryEntry(oc, instanceID, false, 5*time.Minute)
		o.Expect(err).NotTo(o.HaveOccurred(), fmt.Sprintf("registry entry for instance %s still present after cleanup: %v", instanceID, err))

		ginkgo.By("SUCCESS - VM cleanup completed through the reconciler path after a CAA restart")
	})
})

// waitForPodPhase polls until the pod reports the desired phase.
func waitForPodPhase(oc *CLI, namespace, name, phase string, timeout time.Duration) error {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	return wait.PollUntilContextTimeout(ctx, 15*time.Second, timeout, true, func(ctx context.Context) (bool, error) {
		actual, err := oc.AsAdmin().WithoutNamespace().Run("get").Args(
			"pods", name, "-n", namespace, "-o=jsonpath={.status.phase}",
		).OutputContext(ctx)
		if err != nil {
			Logf("get pod %s returned error: %v", name, err)
			return false, nil
		}
		return actual == phase, nil
	})
}

// waitForPeerPodCR waits until the CAA daemon has created a PeerPod CR for
// the (single) peer pod in the namespace, and returns its name and the cloud
// instance ID it records.
func waitForPeerPodCR(oc *CLI, namespace string, timeout time.Duration) (string, string, error) {
	var peerPodName, instanceID string

	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	err := wait.PollUntilContextTimeout(ctx, 15*time.Second, timeout, true, func(ctx context.Context) (bool, error) {
		output, err := oc.AsAdmin().WithoutNamespace().Run("get").Args(
			"peerpods.confidentialcontainers.org", "-n", namespace, "-o=json",
		).OutputContext(ctx)
		if err != nil {
			Logf("get peerpods returned error: %v", err)
			return false, nil
		}
		items := gjson.Get(output, "items")
		if len(items.Array()) != 1 {
			Logf("waiting for exactly one PeerPod CR in namespace %s, have %d", namespace, len(items.Array()))
			return false, nil
		}
		item := items.Array()[0]
		id := gjson.Get(item.Raw, "spec.instanceID").String()
		if id == "" {
			Logf("PeerPod CR has no spec.instanceID yet")
			return false, nil
		}
		peerPodName = gjson.Get(item.Raw, "metadata.name").String()
		instanceID = id
		return true, nil
	})

	return peerPodName, instanceID, err
}

// waitForRegistryEntry polls the peerpods-registry ConfigMap until the given
// instance ID is present (want=true) or absent (want=false).
func waitForRegistryEntry(oc *CLI, instanceID string, want bool, timeout time.Duration) error {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	return wait.PollUntilContextTimeout(ctx, 15*time.Second, timeout, true, func(ctx context.Context) (bool, error) {
		data, err := oc.AsAdmin().WithoutNamespace().Run("get").Args(
			"configmap", peerPodsRegistryName, "-n", opNamespace, "-o=jsonpath={.data}",
		).OutputContext(ctx)
		if err != nil {
			Logf("get %s returned error: %v", peerPodsRegistryName, err)
			return false, nil
		}
		exists := gjson.Get(data, instanceID).Exists()
		if exists == want {
			return true, nil
		}
		Logf("waiting for registry entry %s (want present=%v, have present=%v)", instanceID, want, exists)
		return false, nil
	})
}

// restartCAADaemon deletes the CAA daemonset pods and waits for a complete
// set of fresh, running replacements: as many pods as the DaemonSet
// schedules, all Running again. The DaemonSet object itself is never
// deleted: its lifecycle is a separate scenario from a pod restart. The
// timeout covers the delete and the readiness poll: the context is created
// before the delete so that call is bounded by the same deadline.
func restartCAADaemon(oc *CLI, timeout time.Duration) error {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()

	// The expected population before the restart. The replacement set is
	// complete only when this many pods exist again; anything less means the
	// DaemonSet controller is still recreating pods and a Running subset
	// must not pass.
	desiredRaw, err := oc.AsAdmin().WithoutNamespace().Run("get").Args(
		"daemonset", caaDaemonSetName, "-n", opNamespace,
		"-o=jsonpath={.status.desiredNumberScheduled}",
	).OutputContext(ctx)
	if err != nil {
		return fmt.Errorf("reading the %s expected pod count: %w", caaDaemonSetName, err)
	}
	desired, convErr := strconv.Atoi(strings.TrimSpace(desiredRaw))
	if convErr != nil || desired < 1 {
		return fmt.Errorf("unexpected expected pod count %q for %s", desiredRaw, caaDaemonSetName)
	}

	_, err = oc.AsAdmin().WithoutNamespace().Run("delete").Args(
		"pods", "-n", opNamespace, "-l", "name="+caaDaemonSetName,
	).OutputContext(ctx)
	if err != nil {
		return fmt.Errorf("deleting %s pods: %w", caaDaemonSetName, err)
	}

	return wait.PollUntilContextTimeout(ctx, 15*time.Second, timeout, true, func(ctx context.Context) (bool, error) {
		// Check the Ready condition, not just phase: a pod can be Running
		// while its readiness probe has not passed yet. Pods without a
		// Ready condition (freshly created) are absent from the output, so
		// the count check below catches them.
		output, err := oc.AsAdmin().WithoutNamespace().Run("get").Args(
			"pods", "-n", opNamespace, "-l", "name="+caaDaemonSetName,
			`-o=jsonpath={.items[*].status.conditions[?(@.type=="Ready")].status}`,
		).OutputContext(ctx)
		if err != nil {
			Logf("get %s pods returned error: %v", caaDaemonSetName, err)
			return false, nil
		}
		if output == "" {
			Logf("waiting for %s pods to be recreated", caaDaemonSetName)
			return false, nil
		}
		conditions := splitPhases(output)
		if len(conditions) != desired {
			Logf("%s replacement set incomplete: %d/%d pods have a Ready condition", caaDaemonSetName, len(conditions), desired)
			return false, nil
		}
		for _, c := range conditions {
			if c != "True" {
				Logf("%s pods not all ready yet: %q", caaDaemonSetName, output)
				return false, nil
			}
		}
		return true, nil
	})
}

// waitForPeerPodRemoved polls until the PeerPod CR is fully deleted. Unlike
// deleteKataResource, a stuck-Terminating CR (finalizer never cleared) is a
// failure with diagnostics, because nothing else in this flow removes it.
func waitForPeerPodRemoved(oc *CLI, namespace, name string, timeout time.Duration) error {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	err := wait.PollUntilContextTimeout(ctx, 15*time.Second, timeout, true, func(ctx context.Context) (bool, error) {
		output, err := oc.AsAdmin().WithoutNamespace().Run("get").Args(
			"peerpods.confidentialcontainers.org", name, "-n", namespace,
			"--no-headers", "--ignore-not-found",
		).OutputContext(ctx)
		if err != nil {
			Logf("get peerpod %s returned error: %v", name, err)
			return false, nil
		}
		if output == "" {
			return true, nil
		}
		Logf("waiting for PeerPod %s deletion... (status: %s)", name, output)
		return false, nil
	})
	if err != nil {
		// The polling context is expired at this point; give the
		// diagnostic its own short, bounded context so a hung API call
		// cannot stall the test past the helper's deadline.
		diagCtx, diagCancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer diagCancel()
		state, stateErr := oc.AsAdmin().WithoutNamespace().Run("get").Args(
			"peerpods.confidentialcontainers.org", name, "-n", namespace,
			"-o=jsonpath={.metadata.deletionTimestamp}{'\t'}{.metadata.finalizers}",
		).OutputContext(diagCtx)
		if stateErr == nil {
			return fmt.Errorf("PeerPod %s still present (deletionTimestamp=%q finalizers=%q): %w", name, state, state, err)
		}
	}
	return err
}

func splitPhases(s string) []string {
	var out []string
	current := ""
	for _, r := range s {
		if r == ' ' {
			if current != "" {
				out = append(out, current)
				current = ""
			}
			continue
		}
		current += string(r)
	}
	if current != "" {
		out = append(out, current)
	}
	return out
}
