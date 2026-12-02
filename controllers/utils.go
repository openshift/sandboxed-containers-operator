package controllers

import (
	"context"
	"fmt"
	"os"
	"strings"
	"sync"
	"time"

	yaml "github.com/ghodss/yaml"
	"github.com/go-logr/logr"
	configv1 "github.com/openshift/api/config/v1"
	mcfgv1 "github.com/openshift/api/machineconfiguration/v1"
	operatorv1 "github.com/openshift/api/operator/v1"
	ccov1 "github.com/openshift/cloud-credential-operator/pkg/apis/cloudcredential/v1"
	"github.com/openshift/oc/pkg/cli/admin/release"
	kataconfigurationv1 "github.com/openshift/sandboxed-containers-operator/api/v1"
	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	k8serrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/apimachinery/pkg/types"
	k8sversion "k8s.io/apimachinery/pkg/util/version"
	"k8s.io/cli-runtime/pkg/genericiooptions"
	"k8s.io/client-go/discovery"
	"k8s.io/client-go/kubernetes"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/config"
)

const (
	peerPodsSecretName = "peer-pods-secret"
	FeatureGatesCM     = "osc-feature-gates"
)

// Define a struct to represent event information
type eventInfo struct {
	timestamp time.Time
	key       string
}

// Map to store the recently generated events
var eventCache = make(map[string]eventInfo)
var mutex = &sync.Mutex{}

// IsOpenShift detects if we are running in OpenShift using the discovery client
func IsOpenShift() (bool, error) {
	cfg, err := config.GetConfig()
	if err != nil {
		return false, err
	}

	discoveryClient, err := discovery.NewDiscoveryClientForConfig(cfg)
	if err != nil {
		return false, err
	}

	// Get a list of all API's on the cluster
	apiGroup, _, err := discoveryClient.ServerGroupsAndResources()
	if err != nil {
		return false, err
	}

	for i := 0; i < len(apiGroup); i++ {
		if apiGroup[i].Name == "config.openshift.io" {
			return true, nil
		}
	}

	return false, nil
}

func parseJobYAML(yamlData []byte) (*batchv1.Job, error) {
	job := &batchv1.Job{}
	err := yaml.Unmarshal(yamlData, job)
	if err != nil {
		return nil, err
	}
	return job, nil
}

// Method to read yaml file.
// The full path of the yaml file is passed as an argument
// Returns the yaml data and an error
func readYamlFile(yamlFile string) ([]byte, error) {
	yamlData, err := os.ReadFile(yamlFile)
	if err != nil {
		return nil, err
	}
	return yamlData, nil
}

func parseMachineConfigYAML(yamlData []byte) (*mcfgv1.MachineConfig, error) {
	machineConfig := &mcfgv1.MachineConfig{}
	err := yaml.Unmarshal(yamlData, machineConfig)
	if err != nil {
		return nil, err
	}
	return machineConfig, nil
}

func parseCredentialsRequestYAML(yamlData []byte) (*ccov1.CredentialsRequest, error) {
	credentialsRequest := &ccov1.CredentialsRequest{}
	err := yaml.Unmarshal(yamlData, credentialsRequest)
	if err != nil {
		return nil, err
	}
	return credentialsRequest, nil
}

// Method to parse config map yaml
// Returns a pointer to a ConfigMap object and an error

func parseConfigMapYAML(yamlData []byte) (*corev1.ConfigMap, error) {
	configMap := &corev1.ConfigMap{}
	err := yaml.Unmarshal(yamlData, configMap)
	if err != nil {
		return nil, err
	}
	return configMap, nil
}

// Method to create Kubernetes event
// Input: clientset, event object, cachekey, createoptions
// The cache-key is used to avoid emitting frequent events for the same object
// Returns an error

func createKubernetesEvent(clientset *kubernetes.Clientset, event *corev1.Event, cacheKey string, createOptions metav1.CreateOptions) error {
	// Define the suppression duration for the event
	suppressionDuration := 2 * time.Minute

	// Check if an event with the same reason has been created recently
	mutex.Lock()
	if info, ok := eventCache[cacheKey]; ok {
		// Calculate the time elapsed since the last event with the same reason
		elapsedTime := time.Since(info.timestamp)
		// If less than a certain duration, suppress the event creation
		if elapsedTime < suppressionDuration {
			mutex.Unlock()
			return nil
		}
	}
	// Save the event information to the cache
	eventCache[cacheKey] = eventInfo{timestamp: time.Now(), key: event.Reason}
	mutex.Unlock()

	_, err := clientset.CoreV1().Events(event.InvolvedObject.Namespace).Create(context.TODO(), event, createOptions)
	if err != nil {
		return err
	}
	return nil
}

// Method to get peer-pods-secret object
func getPeerPodsSecret(c client.Client) (*corev1.Secret, error) {
	peerPodsSecret := &corev1.Secret{}

	err := c.Get(context.TODO(), types.NamespacedName{
		Name:      peerPodsSecretName,
		Namespace: OperatorNamespace,
	}, peerPodsSecret)

	if err != nil {
		return nil, err
	}

	return peerPodsSecret, nil
}

// Method to get cloud provider from infrastructure (lowercase)
func getCloudProviderFromInfra(c client.Client) (string, error) {
	return getCloudProviderFromInfraWithContext(context.TODO(), c)
}

// Method to get cloud provider from infrastructure (lowercase)
func getCloudProviderFromInfraWithContext(ctx context.Context, c client.Client) (string, error) {
	infrastructure := &configv1.Infrastructure{}
	err := c.Get(ctx, types.NamespacedName{Name: "cluster"}, infrastructure)
	if err != nil {
		return "", err
	}

	if infrastructure.Status.PlatformStatus == nil {
		return "", fmt.Errorf("Infrastructure.status.platformStatus is empty and is not libvirt")
	} else if string(infrastructure.Status.PlatformStatus.Type) == "None" {
		// For libvirt provider, PlatformStatus.Type is empty string, so returning libvirt provider
		return LibvirtProvider, nil
	}

	return strings.ToLower(string(infrastructure.Status.PlatformStatus.Type)), nil
}

// Method to check if the configMap is relevant for the operator
func isConfigMapRelevant(configMapName string) bool {
	return configMapName == FeatureGatesCM ||
		configMapName == KataAddonConfigMapName ||
		configMapName == peerpodsCMName
}

// Method to get cluster id from ClusterVersion object
func getClusterID(c client.Client) (string, error) {
	// FIXME: Look into having a single util function to return the ClusterVersion
	clusterVersion := &configv1.ClusterVersion{}
	err := c.Get(context.TODO(), types.NamespacedName{Name: "version"}, clusterVersion)
	if err != nil {
		return "", err
	}

	// Return first 8 characters of the cluster id
	return string(clusterVersion.Spec.ClusterID[:8]), nil
}

func updateConfigMap(client client.Client, logger logr.Logger, cmName string, namespace string, newData map[string]string, keysToRemove map[string]string) error {
	// Get current configMap.
	configMap := &corev1.ConfigMap{}
	if err := client.Get(context.TODO(), types.NamespacedName{
		Name:      cmName,
		Namespace: namespace,
	}, configMap); err != nil {
		return err
	}

	update := false

	// Loop over each new value
	// Update the value if it's different.
	// Log the change.
	for key, newValue := range newData {
		if configMap.Data[key] != newValue {
			logger.Info("updateConfigMap", "namespace", namespace, "name", cmName, "key", key, "value", newValue)
			configMap.Data[key] = newValue
			update = true
		}
	}

	// Remove keys that match the values in keysToRemove map
	for key, valueToMatch := range keysToRemove {
		if currentValue, exists := configMap.Data[key]; exists && currentValue == valueToMatch {
			logger.Info("updateConfigMap - removing key", "namespace", namespace, "name", cmName, "key", key)
			delete(configMap.Data, key)
			update = true
		}
	}

	if update {
		// Update the configMap on Kubernetes.
		return client.Update(context.TODO(), configMap)
	} else {
		return nil
	}
}

// GetImageForComponent retrieves the Docker image for a specified component.
// It uses the OpenShift client to fetch the cluster version and then loads the release info.
// It searches for the componentName in the release info and returns the corresponding Docker image.
func GetImageForComponent(componentName string, client client.Client) (string, error) {
	// Fetch the cluster version
	// FIXME: Look into having a single util function to return the ClusterVersion
	clusterVersion := &configv1.ClusterVersion{}
	err := client.Get(context.TODO(), types.NamespacedName{Name: "version"}, clusterVersion)
	if err != nil {
		return "", fmt.Errorf("failed to get cluster version: %w", err)
	}

	releaseImage := clusterVersion.Status.Desired.Image
	if releaseImage == "" {
		return "", fmt.Errorf("no release image found in cluster version")
	}

	// Create IOStreams
	streams := genericiooptions.IOStreams{
		Out:    os.Stdout,
		ErrOut: os.Stderr,
	}

	// Create InfoOptions
	infoOptions := release.NewInfoOptions(streams)

	// Load release info (set retrieveImages to false for faster loading)
	releaseInfo, err := infoOptions.LoadReleaseInfo(releaseImage, false)
	if err != nil {
		fmt.Printf("Error loading release info: %v\n", err)
		return "", err
	}

	// Search for the componentName and return
	for _, tag := range releaseInfo.References.Spec.Tags {
		if tag.Name == componentName {
			// we found the short name in ImageStream
			if tag.From != nil && tag.From.Kind == "DockerImage" {
				return tag.From.Name, nil
			}
		}
	}

	// Didn't find it
	return "", fmt.Errorf("empty result for image name")
}

// GetReleaseImage retrieves the desired cluster release payload image from the ClusterVersion CR.
func GetReleaseImage(ctx context.Context, client client.Client) (string, error) {
	clusterVersion := &configv1.ClusterVersion{}
	err := client.Get(ctx, types.NamespacedName{Name: "version"}, clusterVersion)
	if err != nil {
		return "", fmt.Errorf("failed to get cluster version: %w", err)
	}

	releaseImage := clusterVersion.Status.Desired.Image
	if releaseImage == "" {
		return "", fmt.Errorf("no release image found in cluster version")
	}

	return releaseImage, nil
}

// ResolveExtensionTagFromMap selects the expected extension image from a map of release image stream tags based on the OpenShift major version.
func ResolveExtensionTagFromMap(tagMap map[string]string, versionStr string) string {
	targetTag := "rhel-coreos-extensions"
	if versionParts := strings.Split(versionStr, "."); len(versionParts) > 0 {
		major := versionParts[0]
		if major == "5" {
			targetTag = "rhel-coreos-10-extensions"
		}
	}

	if img, ok := tagMap[targetTag]; ok && img != "" {
		return img
	}

	return ""
}

// GetExtensionImage dynamically resolves the host extension image for the cluster/node platform.
// It returns the extension image, a boolean indicating if it was an explicit environment override, and any error.
func GetExtensionImage(ctx context.Context, client client.Client) (string, bool, error) {
	// 1. Check explicit environment overrides
	if override := os.Getenv("RELATED_IMAGE_KATA_EXTENSION"); override != "" {
		return override, true, nil
	}
	if override := os.Getenv("RELATED_IMAGE_RHEL_COREOS_EXTENSIONS"); override != "" {
		return override, true, nil
	}

	// 2. Fetch the cluster version
	clusterVersion := &configv1.ClusterVersion{}
	err := client.Get(ctx, types.NamespacedName{Name: "version"}, clusterVersion)
	if err != nil {
		return "", false, fmt.Errorf("failed to get cluster version: %w", err)
	}

	releaseImage := clusterVersion.Status.Desired.Image
	if releaseImage == "" && len(clusterVersion.Status.History) > 0 {
		releaseImage = clusterVersion.Status.History[0].Image
	}
	if releaseImage == "" && clusterVersion.Spec.DesiredUpdate != nil {
		releaseImage = clusterVersion.Spec.DesiredUpdate.Image
	}
	if releaseImage == "" {
		return "", false, fmt.Errorf("no release image found in cluster version")
	}

	// 3. Load release info
	streams := genericiooptions.IOStreams{
		Out:    os.Stdout,
		ErrOut: os.Stderr,
	}
	infoOptions := release.NewInfoOptions(streams)
	releaseInfo, err := infoOptions.LoadReleaseInfo(releaseImage, false)
	if err != nil {
		return "", false, fmt.Errorf("error loading release info: %w", err)
	}

	versionStr := clusterVersion.Status.Desired.Version
	if versionStr == "" && len(clusterVersion.Status.History) > 0 {
		versionStr = clusterVersion.Status.History[0].Version
	}
	if versionStr == "" && clusterVersion.Spec.DesiredUpdate != nil {
		versionStr = clusterVersion.Spec.DesiredUpdate.Version
	}

	tagMap := make(map[string]string)
	for _, tag := range releaseInfo.References.Spec.Tags {
		if tag.From != nil && tag.From.Kind == "DockerImage" {
			tagMap[tag.Name] = tag.From.Name
		}
	}

	if img := ResolveExtensionTagFromMap(tagMap, versionStr); img != "" {
		return img, false, nil
	}

	return "", false, fmt.Errorf("no extension image found in release payload")
}

// GetOpenshiftVersion reads the ClusterVersion CR and returns "major.minor".
func GetOpenshiftVersion(ctx context.Context, c client.Client) (string, error) {
	cv := &configv1.ClusterVersion{}
	if err := c.Get(ctx, client.ObjectKey{Name: "version"}, cv); err != nil {
		return "", fmt.Errorf("reading ClusterVersion: %w", err)
	}
	versionStr := cv.Status.Desired.Version
	if versionStr == "" && len(cv.Status.History) > 0 {
		versionStr = cv.Status.History[0].Version
	}
	if versionStr == "" && cv.Spec.DesiredUpdate != nil {
		versionStr = cv.Spec.DesiredUpdate.Version
	}
	if versionStr == "" {
		return "", fmt.Errorf("no version found in ClusterVersion status or spec")
	}
	parts := strings.Split(versionStr, ".")
	if len(parts) < 2 {
		return "", fmt.Errorf("unexpected ClusterVersion format: %q", versionStr)
	}
	return parts[0] + "." + parts[1], nil
}

// IsConsolePluginSupported returns true if the given OCP version supports console plugins (>= 4.22).
func IsConsolePluginSupported(ocpVersion string) bool {
	v, err := k8sversion.ParseGeneric(ocpVersion)
	if err != nil {
		return false
	}
	return v.AtLeast(k8sversion.MajorMinor(4, 22))
}

// labelNodes updates the labels of nodes matching the given selector.
func labelNodes(c client.Client, nodeSelector labels.Selector, newLabels map[string]string) error {
	nodeList := &corev1.NodeList{}
	listOpts := []client.ListOption{
		client.MatchingLabelsSelector{Selector: nodeSelector},
	}

	if err := c.List(context.TODO(), nodeList, listOpts...); err != nil {
		return err
	}

	for _, node := range nodeList.Items {
		if node.Labels == nil {
			node.Labels = map[string]string{}
		}

		for k, v := range newLabels {
			node.Labels[k] = v
		}

		err := c.Update(context.TODO(), &node)
		if err != nil {
			return err
		}
	}
	return nil
}

func HostPathTypePtr(hostPathType corev1.HostPathType) *corev1.HostPathType {
	return &hostPathType
}

func (r *KataConfigOpenShiftReconciler) createAuthJsonSecret() error {
	var err error

	pullSecret := &corev1.Secret{}
	err = r.Client.Get(context.TODO(), types.NamespacedName{Name: "pull-secret", Namespace: "openshift-config"}, pullSecret)
	if err != nil {
		r.Log.Info("Error fetching pull-secret", "err", err)
		return err
	}

	authJsonSecret := corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{
			Name:      "auth-json-secret",
			Namespace: OperatorNamespace,
		},
		Data: map[string][]byte{
			"auth.json": pullSecret.Data[".dockerconfigjson"],
		},
		Type: corev1.SecretTypeOpaque,
	}

	err = r.Client.Create(context.TODO(), &authJsonSecret)
	if err != nil {
		if k8serrors.IsAlreadyExists(err) {
			err = r.Client.Update(context.TODO(), &authJsonSecret)
			if err != nil {
				r.Log.Info("Error updating auth-json-secret", "err", err)
				return err
			}
		} else {
			r.Log.Info("Error creating auth-json-secret", "err", err)
			return err
		}
	}

	return err
}

func (r *KataConfigOpenShiftReconciler) getConfigMapVersion(name, namespace string) (string, bool, error) {
	cm := &corev1.ConfigMap{}
	err := r.Get(context.TODO(), types.NamespacedName{
		Name:      name,
		Namespace: namespace,
	}, cm)
	if err != nil {
		if k8serrors.IsNotFound(err) {
			return "", false, nil // ConfigMap doesn't exist yet
		}
		return "", false, err
	}

	return cm.GetResourceVersion(), true, nil
}

func (r *KataConfigOpenShiftReconciler) getSecretVersion(name, namespace string) (string, bool, error) {
	secret := &corev1.Secret{}
	err := r.Get(context.TODO(), types.NamespacedName{
		Name:      name,
		Namespace: namespace,
	}, secret)
	if err != nil {
		if k8serrors.IsNotFound(err) {
			return "", false, nil
		}
		return "", false, err
	}

	return secret.GetResourceVersion(), true, nil
}

// getProxyEnvVars gets the proxy environment variables if they are set
// Returns a map of the proxy environment variables
func getProxyEnvVars(logger logr.Logger) map[string]string {
	proxyEnvVars := make(map[string]string)
	// Check if the proxy environment variables are set and add them to the map
	for canonical, lower := range map[string]string{
		"HTTP_PROXY":  "http_proxy",
		"HTTPS_PROXY": "https_proxy",
		"NO_PROXY":    "no_proxy",
	} {
		if v, ok := os.LookupEnv(canonical); ok {
			proxyEnvVars[canonical] = v
			proxyEnvVars[lower] = v
		}
	}

	if len(proxyEnvVars) > 0 {
		logger.Info("Using proxy environment variables")
	}

	return proxyEnvVars
}

// getProxyCREnvVars gets the proxy environment variables from the cluster proxy configuration
// Returns a map of the proxy environment variables
func getProxyCREnvVars(ctx context.Context, c client.Client, logger logr.Logger) (map[string]string, error) {
	proxyEnvVars := make(map[string]string)

	proxy := &configv1.Proxy{}
	if err := c.Get(ctx, client.ObjectKey{Name: "cluster"}, proxy); err != nil {
		if k8serrors.IsNotFound(err) {
			return proxyEnvVars, nil
		}
		logger.Error(err, "Failed to get cluster proxy configuration")
		return nil, err

	}
	if proxy.Spec.HTTPProxy != "" {
		proxyEnvVars["HTTP_PROXY"] = proxy.Spec.HTTPProxy
		proxyEnvVars["http_proxy"] = proxy.Spec.HTTPProxy
	}
	if proxy.Spec.HTTPSProxy != "" {
		proxyEnvVars["HTTPS_PROXY"] = proxy.Spec.HTTPSProxy
		proxyEnvVars["https_proxy"] = proxy.Spec.HTTPSProxy
	}

	noProxy := proxy.Status.NoProxy
	if noProxy == "" {
		noProxy = proxy.Spec.NoProxy
	}
	if noProxy != "" {
		proxyEnvVars["NO_PROXY"] = noProxy
		proxyEnvVars["no_proxy"] = noProxy
	}

	if len(proxyEnvVars) > 0 {
		logger.Info("Using proxy configuration from cluster proxy configuration")
	}

	return proxyEnvVars, nil
}

// getEffectiveProxyEnvVars gets the effective proxy environment variables
// It first gets the proxy environment variables from the cluster proxy configuration
// Then it gets the proxy environment variables from the environment
// It returns a slice of corev1.EnvVar with the effective proxy environment variables
func getEffectiveProxyEnvVars(ctx context.Context, c client.Client, logger logr.Logger) ([]corev1.EnvVar, error) {

	effectiveProxyEnvVars := make([]corev1.EnvVar, 0)
	effectiveEnvVars, err := getProxyCREnvVars(ctx, c, logger)
	if err != nil {
		return nil, err
	}

	for key, value := range getProxyEnvVars(logger) {
		effectiveEnvVars[key] = value
	}
	for key, value := range effectiveEnvVars {
		effectiveProxyEnvVars = append(effectiveProxyEnvVars, corev1.EnvVar{
			Name:  key,
			Value: value,
		})
	}
	return effectiveProxyEnvVars, nil
}

const (
	trustedCAMountPath     = "/etc/pki/ca-trust/extracted/pem"
	trustedCAFilename      = trustedCAMountPath + "/tls-ca-bundle.pem"
	trustedCAConfigMapName = "trusted-ca"
)

// Method to generate trusted CA volume config
// Returns a corev1.Volume and a corev1.VolumeMount
// If the trusted CA configmap is found, it returns the configmap volume and volumeMount
// If the trusted CA configmap is not found, it checks if the cluster proxy configuration has a trusted CA config
// If the cluster proxy configuration has a trusted CA config, it creates a new configmap in the namespace
// If the cluster proxy configuration does not have a trusted CA config, it skips the trusted CA configuration
func generateTrustedCAVolumeConfig(c client.Client, kataConfig *kataconfigurationv1.KataConfig, logger logr.Logger) (corev1.Volume, corev1.VolumeMount) {
	volume := corev1.Volume{}
	volumeMount := corev1.VolumeMount{}

	proxy := &configv1.Proxy{}
	trustedCA := &corev1.ConfigMap{}

	err := c.Get(context.TODO(), types.NamespacedName{
		Name:      trustedCAConfigMapName,
		Namespace: OperatorNamespace,
	}, trustedCA)
	if err != nil {
		if k8serrors.IsNotFound(err) {
			logger.Info("Trusted CA ConfigMap not found in namespace, check if it's needed")
			err = c.Get(context.TODO(), client.ObjectKey{Name: "cluster"}, proxy)
			if err != nil {
				logger.Info("Failed to get cluster proxy configuration, skipping trusted CA configuration", "error", err)
				return volume, volumeMount
			}
			if proxy.Spec.TrustedCA.Name != "" {
				logger.Info("Trusted CA config is found in cluster proxy configuration, creating ConfigMap in namespace")
				trustedCA = &corev1.ConfigMap{
					ObjectMeta: metav1.ObjectMeta{
						Name:      trustedCAConfigMapName,
						Namespace: OperatorNamespace,
						Labels: map[string]string{
							"config.openshift.io/inject-trusted-cabundle": "true",
						},
					},
					Data: map[string]string{"ca-bundle.crt": ""},
				}

				err = ctrl.SetControllerReference(kataConfig, trustedCA, c.Scheme())
				if err != nil {
					logger.Info("Failed to set controller reference for trusted CA ConfigMap", "error", err)
					return volume, volumeMount
				}

				err = c.Create(context.TODO(), trustedCA)
				if err != nil {
					logger.Info("Failed to create trusted CA ConfigMap, skipping trusted CA configuration", "error", err)
					return volume, volumeMount
				}
				logger.Info("Trusted CA ConfigMap created")
			} else {
				logger.Info("Trusted CA config is not found in cluster proxy configuration, skipping trusted CA configuration")
				return volume, volumeMount
			}
		} else {
			logger.Info("Failed to get trusted CA configuration", "error", err)
			return volume, volumeMount
		}
	}

	logger.Info("Trusted CA ConfigMap found, creating volume and volume mount")
	volume = corev1.Volume{
		Name: "trusted-ca",
		VolumeSource: corev1.VolumeSource{
			ConfigMap: &corev1.ConfigMapVolumeSource{
				LocalObjectReference: corev1.LocalObjectReference{
					Name: trustedCAConfigMapName,
				},
				Items: []corev1.KeyToPath{
					{
						Key:  "ca-bundle.crt",
						Path: "tls-ca-bundle.pem",
					},
				},
			},
		},
	}
	volumeMount = corev1.VolumeMount{
		Name:      "trusted-ca",
		MountPath: trustedCAMountPath,
		ReadOnly:  true,
	}

	return volume, volumeMount
}

const redactedValue = "REDACTED"

// redactDaemonSet returns a deep copy of the DaemonSet with all
// container and init-container EnvVar values replaced so that
// sensitive data (e.g. proxy credentials) is never written to logs.
func redactDaemonSet(ds *appsv1.DaemonSet) *appsv1.DaemonSet {
	out := ds.DeepCopy()
	redactContainers(out.Spec.Template.Spec.Containers)
	redactContainers(out.Spec.Template.Spec.InitContainers)
	return out
}

func redactContainers(containers []corev1.Container) {
	for i := range containers {
		for j := range containers[i].Env {
			containers[i].Env[j].Value = redactedValue
		}
	}

}

//+kubebuilder:rbac:groups=operator.openshift.io,resources=cloudcredentials,verbs=get;list;watch
//+kubebuilder:rbac:groups=config.openshift.io,resources=authentications,verbs=get;list;watch

// isClusterInTokenBasedAuthMode detects whether the OpenShift cluster is running in
// token-based authentication mode (STS/WIF), regardless of cloud provider.
//
// A cluster is in token-based auth mode when BOTH conditions are met:
// 1. CloudCredential (operator.openshift.io/v1, name: cluster) has spec.credentialsMode == "Manual"
// 2. Authentication (config.openshift.io/v1, name: cluster) has spec.serviceAccountIssuer != "" (non-empty OIDC issuer URL)
//
// Error handling philosophy:
// - NotFound errors → definitely not token-based (resources don't exist)
// - Other errors (API failures, RBAC) → default to true (assume token-based)
//
// Returns:
//   - (true, nil) if the cluster is in token-based auth mode
//   - (false, nil) if not in token-based auth mode (based on actual credential mode and issuer values)
//   - (true, error) if resources cannot be fetched (API errors, RBAC issues, etc.) - defaults to true for safety
func isClusterInTokenBasedAuthMode(c client.Client) (bool, error) {
	ctx := context.Background()

	// 1. Check CloudCredential for Manual credentials mode
	cloudCred := &operatorv1.CloudCredential{}
	if err := c.Get(ctx, client.ObjectKey{Name: "cluster"}, cloudCred); err != nil {
		// Only treat NotFound as "definitely not token-based"
		// For other errors (RBAC, API failures), default to true for safety
		if k8serrors.IsNotFound(err) {
			return false, nil
		}
		return true, fmt.Errorf("failed to get CloudCredential, defaulting to token-based mode: %w", err)
	}

	if cloudCred.Spec.CredentialsMode != operatorv1.CloudCredentialsModeManual {
		return false, nil
	}

	// 2. Check Authentication for non-empty OIDC issuer
	auth := &configv1.Authentication{}
	if err := c.Get(ctx, client.ObjectKey{Name: "cluster"}, auth); err != nil {
		// Only treat NotFound as "definitely not token-based"
		// For other errors (RBAC, API failures), default to true for safety
		if k8serrors.IsNotFound(err) {
			return false, nil
		}
		return true, fmt.Errorf("failed to get Authentication, defaulting to token-based mode: %w", err)
	}

	if auth.Spec.ServiceAccountIssuer == "" {
		return false, nil
	}

	// Both conditions met - cluster is in token-based auth mode
	return true, nil
}
