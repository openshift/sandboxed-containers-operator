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

package main

import (
	"context"
	"crypto/tls"
	"flag"
	"os"

	provider "github.com/confidential-containers/cloud-api-adaptor/src/cloud-providers"
	peerpodcontrollers "github.com/confidential-containers/cloud-api-adaptor/src/peerpod-ctrl/controllers"
	configv1 "github.com/openshift/api/config/v1"
	consolev1 "github.com/openshift/api/console/v1"
	mcfgapi "github.com/openshift/api/machineconfiguration/v1"
	operatorv1 "github.com/openshift/api/operator/v1"
	secv1 "github.com/openshift/api/security/v1"
	openshifttls "github.com/openshift/controller-runtime-common/pkg/tls"
	libgocrypto "github.com/openshift/library-go/pkg/crypto"
	"go.uber.org/zap/zapcore"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	nodeapi "k8s.io/api/node/v1"
	k8serrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	utilruntime "k8s.io/apimachinery/pkg/util/runtime"
	"k8s.io/client-go/discovery"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	_ "k8s.io/client-go/plugin/pkg/client/auth/gcp"
	"k8s.io/client-go/rest"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/cache"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/log/zap"
	"sigs.k8s.io/controller-runtime/pkg/manager"
	"sigs.k8s.io/controller-runtime/pkg/metrics/filters"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"
	"sigs.k8s.io/controller-runtime/pkg/webhook"

	peerpod "github.com/confidential-containers/cloud-api-adaptor/src/peerpod-ctrl/api/v1alpha1"
	ccov1 "github.com/openshift/cloud-credential-operator/pkg/apis/cloudcredential/v1"

	kataconfigurationv1 "github.com/openshift/sandboxed-containers-operator/api/v1"
	"github.com/openshift/sandboxed-containers-operator/controllers"
	// +kubebuilder:scaffold:imports
)

const (
	OperatorNamespace = "openshift-sandboxed-containers-operator"
)

var (
	scheme   = runtime.NewScheme()
	setupLog = ctrl.Log.WithName("setup")
)

func init() {
	utilruntime.Must(clientgoscheme.AddToScheme(scheme))

	utilruntime.Must(nodeapi.AddToScheme(scheme))

	utilruntime.Must(secv1.AddToScheme(scheme))

	utilruntime.Must(mcfgapi.Install(scheme))

	utilruntime.Must(kataconfigurationv1.AddToScheme(scheme))

	utilruntime.Must(peerpod.AddToScheme(scheme))

	utilruntime.Must(configv1.AddToScheme(scheme))

	utilruntime.Must(consolev1.Install(scheme))

	utilruntime.Must(operatorv1.AddToScheme(scheme))

	utilruntime.Must(ccov1.AddToScheme(scheme))
	// +kubebuilder:scaffold:scheme
}

func SetTimeEncoderToRfc3339() zap.Opts {
	return func(o *zap.Options) {
		o.TimeEncoder = zapcore.RFC3339TimeEncoder
	}
}

func main() {
	var metricsAddr string
	var enableLeaderElection bool
	flag.StringVar(&metricsAddr, "metrics-bind-address", ":8443", "The address the metric endpoint binds to.")
	flag.BoolVar(&enableLeaderElection, "leader-elect", false,
		"Enable leader election for controller manager. "+
			"Enabling this will ensure there is only one active controller manager.")
	flag.Parse()

	ctrl.SetLogger(zap.New(zap.UseDevMode(true), SetTimeEncoderToRfc3339()))

	// Cancellable context: SecurityProfileWatcher cancels it when the TLS profile changes,
	// triggering a graceful shutdown so the operator restarts with the new profile.
	ctx, cancel := context.WithCancel(ctrl.SetupSignalHandler())
	defer cancel()

	cfg := ctrl.GetConfigOrDie()

	isOpenshift, err := controllers.IsOpenShift()
	if err != nil {
		setupLog.Error(err, "unable to use discovery client")
		os.Exit(1)
	}

	// Temporary client used only to fetch the initial TLS profile before the manager starts.
	tempClient, err := client.New(cfg, client.Options{Scheme: scheme})
	if err != nil {
		setupLog.Error(err, "unable to create temporary client")
		os.Exit(1)
	}

	// On non-OpenShift clusters the config.openshift.io/APIServer CRD is absent, so skip
	// the fetch and leave tlsOptsList empty to use controller-runtime's TLS defaults.
	var (
		tlsProfileSpec  configv1.TLSProfileSpec
		tlsAdherence    configv1.TLSAdherencePolicy
		tlsOptsList     []func(*tls.Config)
		honorTLSProfile bool
	)
	if isOpenshift {
		tlsProfileSpec, err = openshifttls.FetchAPIServerTLSProfile(ctx, tempClient)
		if err != nil {
			if !k8serrors.IsNotFound(err) {
				setupLog.Error(err, "unable to fetch TLS profile from APIServer CR")
				os.Exit(1)
			}
			setupLog.Info("APIServer CR not found, falling back to Intermediate TLS profile")
			tlsProfileSpec = *configv1.TLSProfiles[configv1.TLSProfileIntermediateType]
		}
		tlsAdherence, err = openshifttls.FetchAPIServerTLSAdherencePolicy(ctx, tempClient)
		if err != nil {
			if !k8serrors.IsNotFound(err) {
				setupLog.Error(err, "unable to fetch TLS adherence policy from APIServer CR")
				os.Exit(1)
			}
			setupLog.Info("APIServer CR not found, defaulting to no-opinion TLS adherence")
		}
		honorTLSProfile = libgocrypto.ShouldHonorClusterTLSProfile(tlsAdherence)
		setupLog.Info("TLS adherence policy", "adherence", tlsAdherence, "honorProfile", honorTLSProfile)

		effectiveProfile := tlsProfileSpec
		if !honorTLSProfile {
			effectiveProfile = *configv1.TLSProfiles[configv1.TLSProfileIntermediateType]
		}
		tlsOpt, unsupportedCiphers := openshifttls.NewTLSConfigFromProfile(effectiveProfile)
		if len(unsupportedCiphers) > 0 {
			setupLog.Info("TLS profile contains ciphers not supported by Go crypto/tls, ignoring them", "ciphers", unsupportedCiphers)
		}
		tlsOptsList = []func(*tls.Config){tlsOpt}
	}

	// Console plugins deployed by this operator. Declared here so that they can
	// still be removed on uninstall even when the console plugin controllers
	// were never registered (e.g. on an unsupported OCP version).
	consolePlugins := []struct {
		name        string
		displayName string
		imageEnvVar string
	}{
		{"osc-openshift-console-plugin", "OpenShift Sandboxed Containers", "RELATED_IMAGE_OSC_CONSOLE_PLUGIN"},
		{"coco-openshift-console-plugin", "Confidential Containers", "RELATED_IMAGE_COCO_CONSOLE_PLUGIN"},
	}

	// Cache key for the ClusterServiceVersion watched by the console plugin
	// controllers (see ConsolePluginReconciler.SetupWithManager). The GVK is
	// spelled out here rather than shared with that code so the cache scope
	// remains verifiable by static inspection of this file.
	csvCacheKey := &unstructured.Unstructured{}
	csvCacheKey.SetGroupVersionKind(schema.GroupVersionKind{
		Group:   "operators.coreos.com",
		Version: "v1alpha1",
		Kind:    "ClusterServiceVersion",
	})

	csvServed, err := csvAPIServed(ctx, cfg, csvCacheKey.GroupVersionKind())
	if err != nil {
		if ctx.Err() != nil {
			setupLog.Error(err, "startup cancelled while determining whether the ClusterServiceVersion API is served")
			os.Exit(1)
		}
		// Discovery can fail transiently, for example while the apiserver is
		// rolling out or an aggregated API is briefly unavailable (503, which
		// is not IsNotFound). Assume the API is served: keeping the entry
		// scoped is the safe default, because dropping it would silently
		// restore the cluster-wide ClusterServiceVersion informer this
		// scoping exists to prevent. If the API really is absent, building
		// the cache fails loudly and the manager retries on restart.
		setupLog.Error(err, "could not determine whether the ClusterServiceVersion API is served, assuming it is")
		csvServed = true
	}

	// The controller runtime can end up caching all objects in the cluster and cause OOM.
	cacheOptions := cache.Options{
		ByObject: map[client.Object]cache.ByObject{
			&corev1.Secret{}: {
				// Restrict caching to namespaces where we access secrets
				Namespaces: map[string]cache.Config{
					controllers.OperatorNamespace: {},
					"openshift-config":            {}, // for global pull-secrets
				},
			},
			&corev1.ConfigMap{}: {
				// Same for config maps
				Namespaces: map[string]cache.Config{
					controllers.OperatorNamespace:           {},
					controllers.DashboardConfigMapNamespace: {},
				},
			},
			&corev1.Pod{}: {}, // needed by OscMetricsCollector; cluster-wide
			&appsv1.Deployment{}: {
				Namespaces: map[string]cache.Config{
					controllers.OperatorNamespace: {},
				},
			},
			&corev1.Service{}: {
				Namespaces: map[string]cache.Config{
					controllers.OperatorNamespace: {},
				},
			},
			&networkingv1.NetworkPolicy{}: {
				Namespaces: map[string]cache.Config{
					controllers.OperatorNamespace: {},
				},
			},
			// OLM copies every AllNamespaces CSV into every namespace, so a
			// cluster-wide CSV informer scales with namespaces x operators and
			// dwarfs the manager's memory limit. The console plugin controllers
			// only ever look at CSVs of this operator, which live here.
			csvCacheKey: {
				Namespaces: map[string]cache.Config{
					controllers.OperatorNamespace: {},
				},
			},
		},
	}

	// Building the cache resolves the REST mapping of every ByObject key, so
	// leaving this entry in place on a cluster that does not serve the CSV API
	// would stop the manager from starting. The console plugin controllers are
	// still registered there, because they are gated on the OpenShift version
	// alone, so they are told not to watch CSVs: without this entry such a
	// watch would fall back to the cluster-wide default cache.
	if !csvServed {
		setupLog.Info("ClusterServiceVersion API is not served, omitting its cache entry")
		delete(cacheOptions.ByObject, csvCacheKey)
	}

	mgr, err := ctrl.NewManager(cfg, ctrl.Options{
		Scheme: scheme,
		Metrics: metricsserver.Options{
			BindAddress:    metricsAddr,
			SecureServing:  true,
			FilterProvider: filters.WithAuthenticationAndAuthorization,
			TLSOpts:        tlsOptsList,
		},
		WebhookServer: webhook.NewServer(webhook.Options{
			Port:    9443,
			TLSOpts: tlsOptsList,
		}),
		LeaderElection:   enableLeaderElection,
		LeaderElectionID: "290f4947.kataconfiguration.openshift.io",
		Cache:            cacheOptions,
	})
	if err != nil {
		setupLog.Error(err, "unable to start manager")
		os.Exit(1)
	}

	if isOpenshift {
		// Watch APIServer CR for TLS profile changes; graceful shutdown triggers a restart
		// so the new profile is applied to all connections.
		watcher := &openshifttls.SecurityProfileWatcher{
			Client:                    mgr.GetClient(),
			InitialTLSProfileSpec:     tlsProfileSpec,
			InitialTLSAdherencePolicy: tlsAdherence,
			OnProfileChange: func(_ context.Context, _, _ configv1.TLSProfileSpec) {
				setupLog.Info("TLS profile changed, triggering graceful restart")
				cancel()
			},
			OnAdherencePolicyChange: func(_ context.Context, _, _ configv1.TLSAdherencePolicy) {
				setupLog.Info("TLS adherence policy changed, triggering graceful restart")
				cancel()
			},
		}
		if err := watcher.SetupWithManager(mgr); err != nil {
			setupLog.Error(err, "unable to set up TLS profile watcher")
			os.Exit(1)
		}

		err = fixScc(ctx, mgr)
		if err != nil {
			setupLog.Error(err, "unable to create SCC")
			os.Exit(1)
		}

		err = labelNamespace(ctx, mgr)
		if err != nil {
			setupLog.Error(err, "unable to add labels to namespace")
			os.Exit(1)
		}

		setupLog.Info("added labels")

		// Detected once; gates feature registration below.
		ocpVersion, versionErr := controllers.GetOpenshiftVersion(ctx, tempClient)
		if versionErr != nil {
			setupLog.Error(versionErr, "unable to detect OpenShift version")
			os.Exit(1)
		}
		vapSupport := controllers.VAPSupportUnknown
		if controllers.IsVAPSupported(ocpVersion) {
			vapSupport = controllers.VAPSupportYes
		} else {
			vapSupport = controllers.VAPSupportNo
			setupLog.Info("OCP version < 4.17 — the PeerPod admission policy cannot be enforced (ValidatingAdmissionPolicy unavailable)",
				"detectedVersion", ocpVersion)
		}

		if err = (&controllers.KataConfigOpenShiftReconciler{
			Client:          mgr.GetClient(),
			Log:             ctrl.Log.WithName("controllers").WithName("KataConfig"),
			Scheme:          mgr.GetScheme(),
			TLSProfileSpec:  tlsProfileSpec,
			HonorTLSProfile: honorTLSProfile,
			VAPSupport:      vapSupport,
		}).SetupWithManager(mgr); err != nil {
			setupLog.Error(err, "unable to create KataConfig controller for OpenShift cluster", "controller", "KataConfig")
			os.Exit(1)
		}

		if err = (&peerpodcontrollers.PeerPodReconciler{
			Client: mgr.GetClient(),
			Scheme: mgr.GetScheme(),
			// setting an empty array will delegate Provider creation to reconcile time, make sure RBAC permits:
			//+kubebuilder:rbac:groups="",resourceNames=peer-pods-cm;peer-pods-secret,resources=configmaps;secrets,verbs=get
			Providers: map[string]provider.Provider{},
		}).SetupWithManager(mgr); err != nil {
			setupLog.Error(err, "unable to create peerpod resources controller", "controller", "PeerPod")
			os.Exit(1)
		}

		if versionErr == nil && controllers.IsConsolePluginSupported(ocpVersion) {
			setupLog.Info("Detected OCP version for console plugins", "version", ocpVersion)
			for _, cp := range consolePlugins {
				if err = (&controllers.ConsolePluginReconciler{
					Client:            mgr.GetClient(),
					Scheme:            mgr.GetScheme(),
					PluginName:        cp.name,
					DisplayName:       cp.displayName,
					ImageEnvVar:       cp.imageEnvVar,
					OperatorCSVPrefix: "sandboxed-containers-operator",
					CSVAPIServed:      csvServed,
				}).SetupWithManager(mgr); err != nil {
					setupLog.Error(err, "unable to create controller", "controller", "ConsolePlugin", "plugin", cp.name)
					os.Exit(1)
				}
			}
		} else if versionErr == nil {
			setupLog.Info("OCP version < 4.22 — console plugin controllers will not be registered",
				"detectedVersion", ocpVersion)
		}
	}

	if err = (&kataconfigurationv1.KataConfig{}).SetupWebhookWithManager(mgr); err != nil {
		setupLog.Error(err, "unable to create webhook", "webhook", "KataConfig")
		os.Exit(1)
	}

	if err = (&controllers.SecretReconciler{
		Client: mgr.GetClient(),
		Scheme: mgr.GetScheme(),
		Log:    ctrl.Log.WithName("controllers").WithName("Credentials"),
	}).SetupWithManager(mgr); err != nil {
		setupLog.Error(err, "unable to create controller", "controller", "Credentials")
		os.Exit(1)
	}

	if err = (&controllers.RuntimeClassReconciler{
		Client: mgr.GetClient(),
		Scheme: mgr.GetScheme(),
		Log:    ctrl.Log.WithName("controllers").WithName("RuntimeClass"),
	}).SetupWithManager(mgr); err != nil {
		setupLog.Error(err, "unable to create controller", "controller", "RuntimeClass")
		os.Exit(1)
	}
	// +kubebuilder:scaffold:builder

	if err := controllers.RegisterOscMetricsCollector(mgr); err != nil {
		setupLog.Error(err, "unable to register OSC metrics collector")
		os.Exit(1)
	}

	setupLog.Info("starting manager")
	startErr := mgr.Start(ctx)

	// The manager has stopped: if the operator is being uninstalled, remove the
	// console plugin resources OLM cannot delete itself (cluster-scoped
	// ConsolePlugin CRs and the Console operator configuration). OLM deletes
	// the operator Deployment when the operator is removed, so this is the
	// only point where cleanup is guaranteed to run while the process is alive.
	// The Deployment name is needed to tell an uninstall from a restart under
	// OLMv1, which creates no CSV to look at.
	if isOpenshift {
		pluginNames := make([]string, 0, len(consolePlugins))
		for _, cp := range consolePlugins {
			pluginNames = append(pluginNames, cp.name)
		}

		// The PeerPod admission policy and its binding are cluster-scoped
		// objects the operator creates at runtime; OLM cannot delete them.
		// Runs before the console plugin cleanup: the 10s termination grace
		// is shorter than the 15s cleanup timeouts, so a stalled first
		// call starves the second — the security boundary goes first.
		if err := controllers.CleanupPeerPodVAPOnUninstall(cfg, scheme, os.Getenv("POD_NAMESPACE"),
			"sandboxed-containers-operator", "controller-manager", setupLog); err != nil {
			setupLog.Error(err, "failed to clean up the PeerPod admission policy on uninstall")
		}

		if err := controllers.CleanupConsolePluginsOnUninstall(cfg, scheme, os.Getenv("POD_NAMESPACE"),
			"sandboxed-containers-operator", "controller-manager", pluginNames, setupLog); err != nil {
			setupLog.Error(err, "failed to clean up console plugin resources on uninstall")
		}
	}

	if startErr != nil {
		setupLog.Error(startErr, "problem running manager")
		os.Exit(1)
	}
}

// csvAPIServed reports whether the cluster serves the OLMv0 ClusterServiceVersion
// API. Clusters without it are supported: findOperatorCSV treats a no-match as
// "not installed by OLMv0", and the console plugin controllers that watch CSVs are
// only registered on OpenShift 4.22 and later.
func csvAPIServed(ctx context.Context, cfg *rest.Config, gvk schema.GroupVersionKind) (bool, error) {
	discoveryClient, err := discovery.NewDiscoveryClientForConfig(cfg)
	if err != nil {
		return false, err
	}

	// DiscoveryClient.ServerResourcesForGroupVersion issues its request with
	// context.TODO(), so it cannot observe startup cancellation. Perform the
	// same discovery GET through the REST client with the caller's context.
	path := "/apis/" + gvk.GroupVersion().String()
	if gvk.Group == "" {
		path = "/api/" + gvk.Version
	}

	resources := &metav1.APIResourceList{}
	if err := discoveryClient.RESTClient().Get().AbsPath(path).Do(ctx).Into(resources); err != nil {
		if k8serrors.IsNotFound(err) {
			return false, nil
		}
		return false, err
	}

	for _, resource := range resources.APIResources {
		if resource.Kind == gvk.Kind {
			return true, nil
		}
	}
	return false, nil
}

func fixScc(ctx context.Context, mgr manager.Manager) error {

	scc := controllers.GetScc()
	err := mgr.GetAPIReader().Get(ctx, client.ObjectKeyFromObject(scc), scc)
	if err != nil {
		if k8serrors.IsNotFound(err) {
			// Nothing to do.
			err = nil
		}
	} else if scc.SELinuxContext.Type == secv1.SELinuxStrategyMustRunAs {
		// A 1.2-style SCC breaks the MCO. This was fixed by
		// commit d4745883e38f, i.e. OSC >= 1.3 doesn't create
		// broken SCC anymore, but an existing instance still
		// needs to be fixed.
		setupLog.Info("Fixing SCC")
		scc.SELinuxContext = secv1.SELinuxContextStrategyOptions{
			Type: secv1.SELinuxStrategyRunAsAny,
		}
		err = mgr.GetClient().Update(ctx, scc)
	}

	return err
}

func labelNamespace(ctx context.Context, mgr manager.Manager) error {

	ns := &corev1.Namespace{
		ObjectMeta: metav1.ObjectMeta{
			Name: OperatorNamespace,
		},
	}
	err := mgr.GetAPIReader().Get(ctx, client.ObjectKeyFromObject(ns), ns)
	if err != nil {
		setupLog.Error(err, "Unable to add label to the namespace")
		return err
	}

	setupLog.Info("Labelling Namespace")
	setupLog.Info("Labels: ", "Labels", ns.ObjectMeta.Labels)
	// Add namespace label to align with newly introduced Pod Security Admission controller
	ns.ObjectMeta.Labels["openshift.io/cluster-monitoring"] = "true"
	ns.ObjectMeta.Labels["pod-security.kubernetes.io/enforce"] = "privileged"
	ns.ObjectMeta.Labels["pod-security.kubernetes.io/audit"] = "privileged"
	ns.ObjectMeta.Labels["pod-security.kubernetes.io/warn"] = "privileged"

	return mgr.GetClient().Update(ctx, ns)
}
