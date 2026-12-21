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

package controllers_test

import (
	"context"
	"errors"
	"os"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	"k8s.io/client-go/rest"
	"k8s.io/utils/ptr"
	"sigs.k8s.io/controller-runtime/pkg/cache"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/envtest"

	"github.com/openshift/sandboxed-containers-operator/controllers"
)

// The console plugin controllers watch ClusterServiceVersion. Predicates filter
// events, not the cache, so without a Namespaces entry in the manager cache the
// informer keeps every CSV in the cluster in memory. OLM copies each
// AllNamespaces CSV into every namespace, so that grows as namespaces x
// operators: on a 262-namespace cluster with 6,051 CSVs it was ~1.5 GiB of live
// heap against a 256Mi limit, OOMKilling controller-manager and taking the
// failurePolicy: Fail KataConfig webhook down with it.
//
// This asserts the scoping directly: one CSV in the operator namespace and one
// outside it, and the scoped informer must only ever hold the first.

var csvGVK = schema.GroupVersionKind{
	Group:   "operators.coreos.com",
	Version: "v1alpha1",
	Kind:    "ClusterServiceVersion",
}

const cacheScopeForeignNamespace = "some-other-operator-ns"

func csvCacheKey() *unstructured.Unstructured {
	u := &unstructured.Unstructured{}
	u.SetGroupVersionKind(csvGVK)
	return u
}

func csvTestCRD() *apiextensionsv1.CustomResourceDefinition {
	return &apiextensionsv1.CustomResourceDefinition{
		ObjectMeta: metav1.ObjectMeta{Name: "clusterserviceversions.operators.coreos.com"},
		Spec: apiextensionsv1.CustomResourceDefinitionSpec{
			Group: csvGVK.Group,
			Names: apiextensionsv1.CustomResourceDefinitionNames{
				Plural:   "clusterserviceversions",
				Singular: "clusterserviceversion",
				Kind:     csvGVK.Kind,
				ListKind: csvGVK.Kind + "List",
			},
			Scope: apiextensionsv1.NamespaceScoped,
			Versions: []apiextensionsv1.CustomResourceDefinitionVersion{{
				Name:    csvGVK.Version,
				Served:  true,
				Storage: true,
				Schema: &apiextensionsv1.CustomResourceValidation{
					OpenAPIV3Schema: &apiextensionsv1.JSONSchemaProps{
						Type:                   "object",
						XPreserveUnknownFields: ptr.To(true),
					},
				},
			}},
		},
	}
}

func newCSV(name, namespace string) *unstructured.Unstructured {
	u := csvCacheKey()
	u.SetName(name)
	u.SetNamespace(namespace)
	return u
}

func startCSVCache(t *testing.T, cfg *rest.Config, scheme *runtime.Scheme, byObject map[client.Object]cache.ByObject) cache.Cache {
	t.Helper()

	c, err := cache.New(cfg, cache.Options{Scheme: scheme, ByObject: byObject})
	if err != nil {
		t.Fatalf("cache.New: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	started := make(chan error, 1)
	go func() { started <- c.Start(ctx) }()
	t.Cleanup(func() {
		cancel()
		if err := <-started; err != nil && !errors.Is(err, context.Canceled) {
			t.Errorf("cache.Start: %v", err)
		}
	})

	syncCtx, syncCancel := context.WithTimeout(ctx, time.Minute)
	defer syncCancel()
	// Creating the informer is what Watches(csvObj, ...) does at controller start.
	if _, err := c.GetInformer(syncCtx, csvCacheKey()); err != nil {
		t.Fatalf("GetInformer: %v", err)
	}
	if !c.WaitForCacheSync(syncCtx) {
		t.Fatal("cache did not sync")
	}
	return c
}

func cachedCSVNames(t *testing.T, c cache.Cache) []string {
	t.Helper()

	list := &unstructured.UnstructuredList{}
	list.SetGroupVersionKind(csvGVK.GroupVersion().WithKind(csvGVK.Kind + "List"))
	if err := c.List(context.Background(), list); err != nil {
		t.Fatalf("listing CSVs through the cache: %v", err)
	}

	names := make([]string, 0, len(list.Items))
	for _, item := range list.Items {
		names = append(names, item.GetNamespace()+"/"+item.GetName())
	}
	return names
}

func TestCSVCacheIsNamespaceScoped(t *testing.T) {
	if os.Getenv("KUBEBUILDER_ASSETS") == "" {
		t.Skip("KUBEBUILDER_ASSETS is not set, skipping envtest-based cache scope test")
	}

	testEnv := &envtest.Environment{
		CRDInstallOptions: envtest.CRDInstallOptions{
			CRDs: []*apiextensionsv1.CustomResourceDefinition{csvTestCRD()},
		},
	}
	cfg, err := testEnv.Start()
	if err != nil {
		t.Fatalf("starting the test environment: %v", err)
	}
	t.Cleanup(func() {
		if stopErr := testEnv.Stop(); stopErr != nil {
			t.Logf("stopping the test environment: %v", stopErr)
		}
	})

	scheme := runtime.NewScheme()
	if err := clientgoscheme.AddToScheme(scheme); err != nil {
		t.Fatalf("building the scheme: %v", err)
	}

	cl, err := client.New(cfg, client.Options{Scheme: scheme})
	if err != nil {
		t.Fatalf("client.New: %v", err)
	}

	ctx := context.Background()
	for _, namespace := range []string{controllers.OperatorNamespace, cacheScopeForeignNamespace} {
		ns := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: namespace}}
		if err := cl.Create(ctx, ns); err != nil {
			t.Fatalf("creating namespace %s: %v", namespace, err)
		}
	}

	ownCSV := "sandboxed-containers-operator.v1.14.1"
	foreignCSV := "some-other-operator.v9.9.9"
	if err := cl.Create(ctx, newCSV(ownCSV, controllers.OperatorNamespace)); err != nil {
		t.Fatalf("creating this operator's CSV: %v", err)
	}
	// Stands in for the AllNamespaces CSVs OLM copies into every namespace.
	if err := cl.Create(ctx, newCSV(foreignCSV, cacheScopeForeignNamespace)); err != nil {
		t.Fatalf("creating a foreign CSV: %v", err)
	}

	t.Run("an unscoped informer caches CSVs from every namespace", func(t *testing.T) {
		// Guards the test itself: if this stops holding, the assertion below
		// no longer proves anything.
		c := startCSVCache(t, cfg, scheme, map[client.Object]cache.ByObject{})
		if got := cachedCSVNames(t, c); len(got) != 2 {
			t.Fatalf("expected a cluster-wide informer to cache both CSVs, cached %v", got)
		}
	})

	t.Run("the scoped informer caches only the operator namespace", func(t *testing.T) {
		c := startCSVCache(t, cfg, scheme, map[client.Object]cache.ByObject{
			csvCacheKey(): {
				Namespaces: map[string]cache.Config{
					controllers.OperatorNamespace: {},
				},
			},
		})
		got := cachedCSVNames(t, c)
		want := controllers.OperatorNamespace + "/" + ownCSV
		if len(got) != 1 || got[0] != want {
			t.Fatalf("expected the scoped informer to cache only %s, cached %v", want, got)
		}
	})
}

// Clusters that do not serve the OLMv0 CSV API are supported: findOperatorCSV
// treats a no-match as "not installed by OLMv0", and the console plugin
// controllers are only registered on OpenShift 4.22 and later. Cache
// construction resolves the REST mapping of every ByObject key, so an entry for
// an absent API would stop the manager from starting on those clusters. This is
// why cmd/manager/main.go drops the entry when csvAPIServed reports false.
func TestCSVCacheEntryRequiresTheAPIToBeServed(t *testing.T) {
	if os.Getenv("KUBEBUILDER_ASSETS") == "" {
		t.Skip("KUBEBUILDER_ASSETS is not set, skipping envtest-based cache scope test")
	}

	// No CRDs installed, so operators.coreos.com/v1alpha1 is not served.
	testEnv := &envtest.Environment{}
	cfg, err := testEnv.Start()
	if err != nil {
		t.Fatalf("starting the test environment: %v", err)
	}
	t.Cleanup(func() {
		if stopErr := testEnv.Stop(); stopErr != nil {
			t.Logf("stopping the test environment: %v", stopErr)
		}
	})

	scheme := runtime.NewScheme()
	if err := clientgoscheme.AddToScheme(scheme); err != nil {
		t.Fatalf("building the scheme: %v", err)
	}

	t.Run("a CSV entry breaks cache construction when the API is absent", func(t *testing.T) {
		_, err := cache.New(cfg, cache.Options{
			Scheme: scheme,
			ByObject: map[client.Object]cache.ByObject{
				csvCacheKey(): {
					Namespaces: map[string]cache.Config{
						controllers.OperatorNamespace: {},
					},
				},
			},
		})
		if err == nil {
			t.Fatal("expected cache construction to fail while the CSV API is not served")
		}
	})

	t.Run("dropping the CSV entry lets the cache build", func(t *testing.T) {
		if _, err := cache.New(cfg, cache.Options{Scheme: scheme}); err != nil {
			t.Fatalf("expected cache construction to succeed without the CSV entry: %v", err)
		}
	})

	// With the entry dropped, a CSV watch registered anyway would take its
	// informer from the cluster-wide default cache as soon as the API shows
	// up. That is why SetupWithManager gates the watch on CSVAPIServed.
	t.Run("a CSV informer from the default cache is cluster-wide", func(t *testing.T) {
		if err := apiextensionsv1.AddToScheme(scheme); err != nil {
			t.Fatalf("adding apiextensions to the scheme: %v", err)
		}
		cl, err := client.New(cfg, client.Options{Scheme: scheme})
		if err != nil {
			t.Fatalf("client.New: %v", err)
		}

		ctx := context.Background()
		if err := cl.Create(ctx, csvTestCRD()); err != nil {
			t.Fatalf("installing the CSV CRD: %v", err)
		}
		for _, ns := range []string{controllers.OperatorNamespace, cacheScopeForeignNamespace} {
			if err := cl.Create(ctx, &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: ns}}); err != nil {
				t.Fatalf("creating namespace %s: %v", ns, err)
			}
		}

		// The CRD has to be established before the informer can list it.
		deadline := time.Now().Add(time.Minute)
		for {
			err := cl.Create(ctx, newCSV("in-operator-ns", controllers.OperatorNamespace))
			if err == nil {
				break
			}
			if time.Now().After(deadline) {
				t.Fatalf("CSV CRD never became usable: %v", err)
			}
			time.Sleep(100 * time.Millisecond)
		}
		if err := cl.Create(ctx, newCSV("elsewhere", cacheScopeForeignNamespace)); err != nil {
			t.Fatalf("creating the foreign CSV: %v", err)
		}

		c := startCSVCache(t, cfg, scheme, nil)
		got := cachedCSVNames(t, c)
		if len(got) != 2 {
			t.Fatalf("expected the default cache to hold both CSVs, got %v", got)
		}
	})
}
