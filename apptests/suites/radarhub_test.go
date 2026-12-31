package suites

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/pem"
	"fmt"
	"math/big"
	"os"
	"path/filepath"
	"strings"
	"time"

	fluxhelmv2 "github.com/fluxcd/helm-controller/api/v2"
	apimeta "github.com/fluxcd/pkg/apis/meta"
	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	ctrlClient "sigs.k8s.io/controller-runtime/pkg/client"

	"github.com/nutanix-cloud-native/nkp-partner-catalog/apptests/catalog"
)

// Radar Hub installs on the NKP management cluster and uses parts of NKP that a
// kind cluster does not have. The test puts a stand-in in place for each one, so
// the application installs exactly as it is in the catalog. No value of the
// application is changed.

const (
	radarHubAppName = "radar-hub"
	// The namespace the application creates for the Hub.
	radarHubNamespace = "radar-hub"

	// The Dex that stands in for NKP's Dex, and the address the Hub reaches it at.
	// On NKP, Dex is served under /dex on the address in ${ingressAddress}, so the
	// test sets ${ingressAddress} to this Service's name inside the cluster.
	radarHubDexName  = "dex"
	radarHubDexHost  = radarHubDexName + "." + catalog.DefaultNamespace + ".svc.cluster.local"
	radarHubDexImage = "ghcr.io/dexidp/dex:v2.45.0"
)

// radarHubStandInCRDs are the NKP APIs the application needs the cluster to
// serve. Each is the smallest CRD that serves the kind: it accepts any object
// and has no controller behind it.
var radarHubStandInCRDs = []struct{ group, version, kind, plural string }{
	// NKP's Dex client API. The application creates a Client for the Hub's
	// sign-in, and NKP's dex-controller registers it in Dex. Nothing registers
	// it here, so the test does not cover signing in.
	{"dex.mesosphere.io", "v1alpha1", "Client", "clients"},
	// Cluster API. The Hub lists Cluster objects to find the clusters NKP
	// manages. The test has none.
	{"cluster.x-k8s.io", "v1beta1", "Cluster", "clusters"},
	// NKP's KommanderCluster. The Hub reads each cluster's Dex client from it.
	{"kommander.mesosphere.io", "v1beta1", "KommanderCluster", "kommanderclusters"},
	// The Cluster API add-on provider for Helm, which NKP runs. The Hub creates
	// a HelmChartProxy to install Radar on each cluster.
	{"addons.cluster.x-k8s.io", "v1alpha1", "HelmChartProxy", "helmchartproxies"},
}

const radarHubStandInCRD = `apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata:
  name: ${plural}.${group}
spec:
  group: ${group}
  scope: Namespaced
  names:
    kind: ${kind}
    listKind: ${kind}List
    plural: ${plural}
    singular: ${singular}
  versions:
    - name: ${version}
      served: true
      storage: true
      schema:
        openAPIV3Schema:
          type: object
          x-kubernetes-preserve-unknown-fields: true
`

const radarHubStandIns = `# Stands in for the kommander namespace of an NKP management cluster. The
# Hub's chart creates a Role there for NKP's Dex clients.
apiVersion: v1
kind: Namespace
metadata:
  name: kommander
---
# Stands in for NKP's Secret tls-root-ca: the CA the Hub trusts when it calls
# Dex, and the CA Radar on each cluster is given to trust the Hub's address.
apiVersion: v1
kind: Secret
metadata:
  name: tls-root-ca
  namespace: ${namespace}
data:
  ca.crt: ${caCert}
---
# The rest stands in for NKP's Dex: a Dex served over TLS under /dex with a
# certificate from the CA above. The Hub stops at startup when it cannot read
# its sign-in provider's configuration, so it needs a real one to become Ready.
apiVersion: v1
kind: Secret
metadata:
  name: ${dexName}-tls
  namespace: ${namespace}
type: kubernetes.io/tls
data:
  tls.crt: ${dexCert}
  tls.key: ${dexKey}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${dexName}
  namespace: ${namespace}
data:
  config.yaml: |
    issuer: https://${dexHost}/dex
    storage:
      type: memory
    web:
      https: 0.0.0.0:5556
      tlsCert: /etc/dex/tls/tls.crt
      tlsKey: /etc/dex/tls/tls.key
    enablePasswordDB: true
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${dexName}
  namespace: ${namespace}
spec:
  replicas: 1
  selector:
    matchLabels:
      app: ${dexName}
  template:
    metadata:
      labels:
        app: ${dexName}
    spec:
      containers:
        - name: dex
          image: ${dexImage}
          args: ["dex", "serve", "/etc/dex/config/config.yaml"]
          ports:
            - name: https
              containerPort: 5556
          readinessProbe:
            httpGet:
              path: /dex/.well-known/openid-configuration
              port: https
              scheme: HTTPS
          volumeMounts:
            - name: config
              mountPath: /etc/dex/config
            - name: tls
              mountPath: /etc/dex/tls
      volumes:
        - name: config
          configMap:
            name: ${dexName}
        - name: tls
          secret:
            secretName: ${dexName}-tls
---
apiVersion: v1
kind: Service
metadata:
  name: ${dexName}
  namespace: ${namespace}
spec:
  selector:
    app: ${dexName}
  ports:
    - name: https
      port: 443
      targetPort: https
`

// newRadarHubTestCerts returns a new CA certificate, and a serving certificate
// and key for host signed by that CA. All three are PEM encoded.
func newRadarHubTestCerts(host string) (caCert, cert, key []byte, err error) {
	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, nil, err
	}
	caTemplate := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "radar-hub apptest CA"},
		NotBefore:             time.Now().Add(-time.Minute),
		NotAfter:              time.Now().Add(24 * time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageCertSign,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTemplate, caTemplate, &caKey.PublicKey, caKey)
	if err != nil {
		return nil, nil, nil, err
	}

	servingKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, nil, err
	}
	servingTemplate := &x509.Certificate{
		SerialNumber: big.NewInt(2),
		Subject:      pkix.Name{CommonName: host},
		DNSNames:     []string{host},
		NotBefore:    time.Now().Add(-time.Minute),
		NotAfter:     time.Now().Add(24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	servingDER, err := x509.CreateCertificate(rand.Reader, servingTemplate, caTemplate, &servingKey.PublicKey, caKey)
	if err != nil {
		return nil, nil, nil, err
	}
	servingKeyDER, err := x509.MarshalECPrivateKey(servingKey)
	if err != nil {
		return nil, nil, nil, err
	}

	caCert = pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER})
	cert = pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: servingDER})
	key = pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: servingKeyDER})
	return caCert, cert, key, nil
}

// expectRadarHubCondition waits until the object has the status condition set
// to True.
func expectRadarHubCondition(apiVersion, kind, namespace, name, condition string) {
	GinkgoHelper()
	obj := &unstructured.Unstructured{}
	obj.SetAPIVersion(apiVersion)
	obj.SetKind(kind)

	Eventually(func() error {
		if err := k8sClient.Get(ctx, ctrlClient.ObjectKey{Namespace: namespace, Name: name}, obj); err != nil {
			return err
		}
		conditions, _, _ := unstructured.NestedSlice(obj.Object, "status", "conditions")
		for _, c := range conditions {
			cond, ok := c.(map[string]interface{})
			if ok && cond["type"] == condition && cond["status"] == string(metav1.ConditionTrue) {
				return nil
			}
		}
		return fmt.Errorf("%s %s is not %s yet", kind, name, condition)
	}).WithPolling(catalog.PollInterval).WithTimeout(5 * time.Minute).Should(Succeed())
}

// radarHubUsesCAFile reports whether the Hub is given a CA file for its sign-in
// provider. The Hub does not start when that file holds no certificate.
func radarHubUsesCAFile() (bool, error) {
	deploy := &appsv1.Deployment{}
	key := ctrlClient.ObjectKey{Namespace: radarHubNamespace, Name: radarHubAppName + "-hub"}
	if err := k8sClient.Get(ctx, key, deploy); err != nil {
		return false, err
	}
	for _, container := range deploy.Spec.Template.Spec.Containers {
		for _, envVar := range container.Env {
			if envVar.Name == "RADAR_HUB_OIDC_CA_FILE" {
				return true, nil
			}
		}
	}
	return false, nil
}

// skipRadarHubOnExistingCluster skips the test when E2E_KUBECONFIG points it at
// an existing cluster. The stand-ins would overwrite the cluster's own Cluster
// API and Dex CRDs and its Secret tls-root-ca, which breaks a real NKP cluster.
func skipRadarHubOnExistingCluster() {
	GinkgoHelper()
	if useExistingCluster {
		Skip("skipping radar-hub: its stand-ins for NKP must not go on an existing cluster, unset E2E_KUBECONFIG")
	}
}

// installRadarHubStandIns creates what Radar Hub uses from an NKP management
// cluster and waits until each part is in place.
func installRadarHubStandIns() {
	GinkgoHelper()

	for _, crd := range radarHubStandInCRDs {
		err := env.ApplyYAMLFileRaw(ctx, []byte(radarHubStandInCRD), map[string]string{
			"group":    crd.group,
			"version":  crd.version,
			"kind":     crd.kind,
			"plural":   crd.plural,
			"singular": strings.ToLower(crd.kind),
		})
		Expect(err).ToNot(HaveOccurred())
	}
	for _, crd := range radarHubStandInCRDs {
		name := crd.plural + "." + crd.group
		expectRadarHubCondition("apiextensions.k8s.io/v1", "CustomResourceDefinition", "", name, "Established")
	}

	caCert, dexCert, dexKey, err := newRadarHubTestCerts(radarHubDexHost)
	Expect(err).ToNot(HaveOccurred())

	err = env.ApplyYAMLFileRaw(ctx, []byte(radarHubStandIns), map[string]string{
		"namespace": catalog.DefaultNamespace,
		"dexName":   radarHubDexName,
		"dexHost":   radarHubDexHost,
		"dexImage":  radarHubDexImage,
		"caCert":    base64.StdEncoding.EncodeToString(caCert),
		"dexCert":   base64.StdEncoding.EncodeToString(dexCert),
		"dexKey":    base64.StdEncoding.EncodeToString(dexKey),
	})
	Expect(err).ToNot(HaveOccurred())
	expectRadarHubCondition("apps/v1", "Deployment", catalog.DefaultNamespace, radarHubDexName, "Available")
}

// radarHubVersionDirs lists the application's version directories in the order
// the shared catalog scenario uses: an upgrade goes from the second to last
// directory to the last.
func radarHubVersionDirs() ([]string, error) {
	return filepath.Glob(filepath.Join("..", "..", "applications", radarHubAppName, "*"))
}

// installRadarHub applies the application from versionDir. The shared catalog
// scenario sets ${releaseName} and ${releaseNamespace}. Radar Hub also needs
// ${ingressAddress}, which NKP reads from the ConfigMap kommander-vars.
func installRadarHub(versionDir string) error {
	path, err := filepath.Abs(filepath.Join(versionDir, "helmrelease"))
	if err != nil {
		return err
	}
	return env.ApplyKustomizations(ctx, path, map[string]string{
		"releaseNamespace": catalog.DefaultNamespace,
		"releaseName":      radarHubAppName,
		"ingressAddress":   radarHubDexHost,
	})
}

// expectRadarHubReady waits until the application's HelmRelease is Ready. With
// a reason, the Ready condition must also have that reason.
func expectRadarHubReady(reason string) {
	GinkgoHelper()
	hr := &fluxhelmv2.HelmRelease{
		TypeMeta: metav1.TypeMeta{
			Kind:       fluxhelmv2.HelmReleaseKind,
			APIVersion: fluxhelmv2.GroupVersion.Version,
		},
		ObjectMeta: metav1.ObjectMeta{
			Name:      radarHubAppName,
			Namespace: catalog.DefaultNamespace,
		},
	}

	Eventually(func() error {
		err := k8sClient.Get(ctx, ctrlClient.ObjectKeyFromObject(hr), hr)
		if err != nil {
			GinkgoWriter.Printf("HelmRelease Get error: %v\n", err)
			return err
		}

		GinkgoWriter.Printf("HelmRelease %s/%s conditions: %v\n",
			hr.Namespace, hr.Name, hr.Status.Conditions)

		for _, cond := range hr.Status.Conditions {
			if cond.Status == metav1.ConditionTrue &&
				cond.Type == apimeta.ReadyCondition &&
				(reason == "" || cond.Reason == reason) {
				GinkgoWriter.Printf("HelmRelease is Ready!\n")
				return nil
			}
		}
		return fmt.Errorf("helm release not ready yet")
	}).WithPolling(catalog.PollInterval).WithTimeout(10 * time.Minute).Should(Succeed())
}

var _ = Describe("radar-hub Tests", Label("radar-hub"), func() {
	Describe("Installing radar-hub", Ordered, Label("install"), func() {
		BeforeAll(func() {
			skipRadarHubOnExistingCluster()

			err := SetupKindCluster()
			Expect(err).ToNot(HaveOccurred())

			err = env.InstallLatestFlux(ctx)
			Expect(err).ToNot(HaveOccurred())
		})

		AfterAll(func() {
			if useExistingCluster || os.Getenv("SKIP_CLUSTER_TEARDOWN") != "" {
				return
			}

			err := env.Destroy(ctx)
			Expect(err).ToNot(HaveOccurred())
		})

		It("should install successfully with default config", func() {
			By("creating stand-ins for the parts of NKP that Radar Hub uses")
			installRadarHubStandIns()
			By("installing cloudnative-pg")
			Expect(installingPrerequisites()).To(Succeed())

			GinkgoWriter.Printf("Installing %s @ %s\n", radarHubAppName, *appVersion)
			err := installRadarHub(filepath.Join("..", "..", "applications", radarHubAppName, *appVersion))
			Expect(err).ToNot(HaveOccurred())
			GinkgoWriter.Printf("Install applied, waiting for HelmRelease to become Ready\n")

			expectRadarHubReady("")
			Expect(radarHubUsesCAFile()).To(BeTrue(), "the Hub must trust the CA in tls-root-ca")
		})

		// NKP leaves ca.crt empty in tls-root-ca when its certificate is publicly
		// trusted. The stand-in Dex is not publicly trusted, so the Hub cannot reach
		// it here. The test covers what the Hub is given, not that it starts.
		It("should not give the Hub an empty CA file", func() {
			secret := &corev1.Secret{}
			key := ctrlClient.ObjectKey{Namespace: catalog.DefaultNamespace, Name: "tls-root-ca"}
			Expect(k8sClient.Get(ctx, key, secret)).To(Succeed())
			secret.Data["ca.crt"] = []byte{}
			Expect(k8sClient.Update(ctx, secret)).To(Succeed())

			Eventually(radarHubUsesCAFile).
				WithPolling(catalog.PollInterval).WithTimeout(3 * time.Minute).Should(BeFalse())
		})
	})

	Describe("Upgrading radar-hub", Ordered, Label("upgrade"), func() {
		var (
			versionDirs []string
			// Set once BeforeAll is past its Skip. AfterAll runs after a skip too,
			// and then there is no cluster of this block to delete.
			clusterSetUp bool
		)

		BeforeAll(func() {
			skipRadarHubOnExistingCluster()

			c := catalog.NewAppScenario(radarHubAppName, *appVersion).(*catalog.App)
			if !c.HasPreviousVersion() {
				Skip("skipping upgrade test: no previous version available")
			}
			clusterSetUp = true

			var err error
			versionDirs, err = radarHubVersionDirs()
			Expect(err).ToNot(HaveOccurred())
			Expect(len(versionDirs)).To(BeNumerically(">=", 2))

			// The install suite leaves kommanderapptest up when SKIP_CLUSTER_TEARDOWN
			// is set. Kind refuses to create that cluster a second time.
			if os.Getenv("SKIP_CLUSTER_TEARDOWN") != "" {
				err = env.Destroy(ctx)
				Expect(err).ToNot(HaveOccurred())
			}

			err = SetupKindCluster()
			Expect(err).ToNot(HaveOccurred())

			err = env.InstallLatestFlux(ctx)
			Expect(err).ToNot(HaveOccurred())
		})

		AfterAll(func() {
			if !clusterSetUp || os.Getenv("SKIP_CLUSTER_TEARDOWN") != "" {
				return
			}

			err := env.Destroy(ctx)
			Expect(err).ToNot(HaveOccurred())
		})

		It("should install the previous version successfully", func() {
			By("creating stand-ins for the parts of NKP that Radar Hub uses")
			installRadarHubStandIns()
			By("installing cloudnative-pg")
			Expect(installingPrerequisites()).To(Succeed())

			err := installRadarHub(versionDirs[len(versionDirs)-2])
			Expect(err).ToNot(HaveOccurred())
			GinkgoWriter.Printf("Previous version install applied, waiting for HelmRelease to become Ready\n")

			expectRadarHubReady("")
		})

		It("should upgrade radar-hub successfully", func() {
			err := installRadarHub(versionDirs[len(versionDirs)-1])
			Expect(err).ToNot(HaveOccurred())
			GinkgoWriter.Printf("Upgrade applied, waiting for HelmRelease upgrade to succeed\n")

			expectRadarHubReady(fluxhelmv2.UpgradeSucceededReason)
		})
	})
})
