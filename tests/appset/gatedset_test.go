// The tenant-onboarding ApplicationSets that apron renders with clearance.gate.agent.gatedSet, run by the real Argo CD
// ApplicationSet controller (github.com/argoproj/argo-cd/v3, the version argocd-apps runs) against a real kube-apiserver
// (envtest). The git generator is Argo CD's own; only the repo-server behind it is replaced by an in-memory tenants repo,
// so identity.yaml files are parsed, flattened and selected exactly as on a cluster. No Argo CD application controller runs:
// an Application deleted with the resources finalizer keeps a deletionTimestamp, which is how a cascade is seen here.
//
//	APRON_GATED_RENDER=<apron render with gatedSet> APRON_GATED_HANDOVER_RENDER=<the same with gatedSetHandover> \
//	APRON_DELETE_GUARD_RENDER=<gatedSet with tenantOnboarding.deleteGuard, validationActions Deny> \
//	APRON_WINDOW_RENDER=<gatedSet with clearance.gate.migration and tenantOnboarding.syncPaused> \
//	KUBEBUILDER_ASSETS=$(setup-envtest use 1.36.2 -p path) go test ./...
//
// TestGatedSet runs without the delete guard, TestDeleteGuard with it (W-46 (d)), TestMigrationWindow on the migration
// window's render. tests/run.sh sets all five. Without them the tests skip, unless APRON_REQUIRE_ENVTEST=1 (CI), where they fail.
package appset

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"reflect"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/go-logr/logr"
	log "github.com/sirupsen/logrus"
	corev1 "k8s.io/api/core/v1"
	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	utilyaml "k8s.io/apimachinery/pkg/util/yaml"
	"k8s.io/client-go/kubernetes"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	"k8s.io/client-go/util/retry"
	ctrl "sigs.k8s.io/controller-runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/config"
	"sigs.k8s.io/controller-runtime/pkg/envtest"
	metricsserver "sigs.k8s.io/controller-runtime/pkg/metrics/server"
	"sigs.k8s.io/yaml"

	"github.com/argoproj/argo-cd/v3/applicationset/controllers"
	"github.com/argoproj/argo-cd/v3/applicationset/generators"
	appsetmetrics "github.com/argoproj/argo-cd/v3/applicationset/metrics"
	"github.com/argoproj/argo-cd/v3/applicationset/utils"
	"github.com/argoproj/argo-cd/v3/common"
	argov1alpha1 "github.com/argoproj/argo-cd/v3/pkg/apis/application/v1alpha1"
	"github.com/argoproj/argo-cd/v3/util/db"
	"github.com/argoproj/argo-cd/v3/util/settings"
)

const (
	ns        = "argocd-apps"
	tenantSet = "tenant-onboarding"
	gatedSet  = "tenant-onboarding-gated"
	finalizer = "resources-finalizer.argocd.argoproj.io"
	protect   = "clearance.hangar.io/protect"
	switched  = "clearance.hangar.io/switched"
	// The same two keys under Clearance's product domain (clearance docs/product-domain.md, "The labels and annotations"):
	// the agent writes both prefixes at migration step 2 and only these at step 3.
	protectDomain  = "clearancehq.dev/protect"
	switchedDomain = "clearancehq.dev/switched"
	// parentSource is the annotation the gated set writes on each Application: its intended sources, for the agent to follow
	// once it has switched the Application (clearance v0.69.1 docs/gate.md, "A switched Application follows its parent: the
	// parent-source annotation (CF-19)").
	parentSource = "clearance.hangar.io/parent-source"
)

// tenantsRepo stands in for the repo-server: the git generator asks it for the files matching a glob.
type tenantsRepo struct {
	mu    sync.Mutex
	files map[string]string
}

func (r *tenantsRepo) set(p, content string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.files[p] = content
}

func (r *tenantsRepo) remove(p string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	delete(r.files, p)
}

func (r *tenantsRepo) GetFiles(_ context.Context, _, _, _, pattern string, _ bool, _ *argov1alpha1.SourceIntegrity) (map[string][]byte, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	out := map[string][]byte{}
	for p, c := range r.files {
		if ok, err := path.Match(pattern, p); err != nil {
			return nil, err
		} else if ok {
			out[p] = []byte(c)
		}
	}
	return out, nil
}

func (r *tenantsRepo) GetDirectories(context.Context, string, string, string, bool, *argov1alpha1.SourceIntegrity) ([]string, error) {
	return nil, nil
}

func identity(app, env, extra string) string {
	return fmt.Sprintf("appName: %s\ngitopsRepoUrl: https://example.test/gitops-%s\ngithubOwner: example\nenv: %s\n%s", app, app, env, extra)
}

// setsFrom turns an apron render's tenant-onboarding chart into the ApplicationSets Helm would apply: the chart's
// templates/render.yaml substitutes the cluster's defaults (fixed test values here), then emits the template once per set
// with that set's literal replacements, which are read from the rendered render.yaml itself.
func setsFrom(t *testing.T, renderDir string) map[string]*argov1alpha1.ApplicationSet {
	t.Helper()
	chart := filepath.Join(renderDir, "02-argocd-apps", "tenant-onboarding", "chart")
	tmpl, err := os.ReadFile(filepath.Join(chart, "applicationset.tmpl.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	rj, err := os.ReadFile(filepath.Join(chart, "templates", "render.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	base := strings.NewReplacer(
		"__SERVICE_NAMESPACE_PATTERN__", "{type}-{app}-{env}",
		"__DESTINATION_NAMESPACE__", `{{ dig "type" "app" . }}-{{.appName}}-{{.env}}`,
		"__DEFAULT_CHART_REPO_URL__", chartRepo,
		"__DEFAULT_CHART_PATH__", "charts/airframe-application",
		"__DEFAULT_CHART_TARGET_REVISION__", "v1.0.0",
		"__OBS_NAMESPACE__", "",
		"__OBS_INSTRUMENTATION__", "",
	).Replace(string(tmpl))
	blocks := regexp.MustCompile(`(?s)\{\{ \$t\s*(.*?)\}\}`).FindAllStringSubmatch(string(rj), -1)
	if len(blocks) != 2 {
		t.Fatalf("render.yaml: want 2 per-set blocks, got %d (is gatedSet on in %s?)", len(blocks), renderDir)
	}
	pair := regexp.MustCompile(`\|\s*replace\s+"([^"]*)"\s+"([^"]*)"`)
	out := map[string]*argov1alpha1.ApplicationSet{}
	for _, b := range blocks {
		text := base
		for _, m := range pair.FindAllStringSubmatch(b[1], -1) {
			text = strings.ReplaceAll(text, m[1], m[2])
		}
		if strings.Contains(text, "__") && regexp.MustCompile(`__[A-Z_]+__`).MatchString(text) {
			t.Fatalf("placeholder left after substitution: %s", regexp.MustCompile(`__[A-Z_]+__`).FindString(text))
		}
		var as argov1alpha1.ApplicationSet
		if err := yaml.UnmarshalStrict([]byte(text), &as); err != nil {
			t.Fatalf("ApplicationSet does not parse: %v", err)
		}
		out[as.Name] = &as
	}
	if out[tenantSet] == nil || out[gatedSet] == nil {
		t.Fatalf("want %s and %s, got %v", tenantSet, gatedSet, out)
	}
	return out
}

// guardObjects reads the delete guard's policy and binding from a render (the chart's templates/delete-guard.yaml has no Helm
// templating: apron's tokens are already substituted).
func guardObjects(t *testing.T, renderDir string) []*unstructured.Unstructured {
	t.Helper()
	f, err := os.Open(filepath.Join(renderDir, "02-argocd-apps", "tenant-onboarding", "chart", "templates", "delete-guard.yaml"))
	if err != nil {
		t.Fatalf("the delete guard is not rendered (is tenantOnboarding.deleteGuard.enabled on in %s?): %v", renderDir, err)
	}
	defer f.Close()
	dec := utilyaml.NewYAMLOrJSONDecoder(f, 4096)
	var out []*unstructured.Unstructured
	for {
		var raw map[string]any
		if err := dec.Decode(&raw); err == io.EOF {
			break
		} else if err != nil {
			t.Fatal(err)
		}
		if raw != nil {
			out = append(out, &unstructured.Unstructured{Object: raw})
		}
	}
	if len(out) != 2 || out[0].GetKind() != "ValidatingAdmissionPolicy" || out[1].GetKind() != "ValidatingAdmissionPolicyBinding" {
		t.Fatalf("delete-guard.yaml: want a policy and its binding, got %d objects", len(out))
	}
	acts, _, _ := unstructured.NestedStringSlice(out[1].Object, "spec", "validationActions")
	if len(acts) != 1 || acts[0] != "Deny" {
		t.Fatalf("delete-guard.yaml: want validationActions [Deny] in APRON_DELETE_GUARD_RENDER, got %v", acts)
	}
	return out
}

// guardUser is the one username the guard's first matchCondition compares with.
func guardUser(t *testing.T, guard []*unstructured.Unstructured) string {
	t.Helper()
	conds, _, _ := unstructured.NestedSlice(guard[0].Object, "spec", "matchConditions")
	if len(conds) == 0 {
		t.Fatal("delete-guard.yaml: no matchConditions")
	}
	expr, _ := conds[0].(map[string]any)["expression"].(string)
	m := regexp.MustCompile(`^request\.userInfo\.username == '([^']+)'$`).FindStringSubmatch(expr)
	if m == nil {
		t.Fatalf("delete-guard.yaml: the first matchCondition is not the username comparison: %q", expr)
	}
	return m[1]
}

func argoCRDs(t *testing.T) []*apiextensionsv1.CustomResourceDefinition {
	t.Helper()
	f, err := os.Open(filepath.Join("..", "..", "templates", "01-argocd-platform", "install.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	dec := utilyaml.NewYAMLOrJSONDecoder(f, 4096)
	var crds []*apiextensionsv1.CustomResourceDefinition
	for {
		var raw map[string]any
		if err := dec.Decode(&raw); err == io.EOF {
			break
		} else if err != nil {
			t.Fatal(err)
		}
		if raw["kind"] != "CustomResourceDefinition" {
			continue
		}
		b, _ := json.Marshal(raw)
		var crd apiextensionsv1.CustomResourceDefinition
		if err := json.Unmarshal(b, &crd); err != nil {
			t.Fatal(err)
		}
		if crd.Spec.Group == "argoproj.io" {
			crds = append(crds, &crd)
		}
	}
	if len(crds) < 3 {
		t.Fatalf("install.yaml: want the Argo CD CRDs, got %d", len(crds))
	}
	return crds
}

type world struct {
	t     *testing.T
	ctx   context.Context
	c     client.Client
	ctrl  client.Client // as the ApplicationSet controller's user (the admin's client when there is no guard)
	repo  *tenantsRepo
	sets  map[string]*argov1alpha1.ApplicationSet
	hsets map[string]*argov1alpha1.ApplicationSet
}

// start runs the ApplicationSet controller against envtest. With guarded, the sets come from APRON_DELETE_GUARD_RENDER (a
// gatedSet render with tenantOnboarding.deleteGuard on, validationActions Deny), its delete guard (the chart's
// delete-guard.yaml) is installed, and the controller runs as the user the guard names: the username is the render
// parameter, so the rendered policy is used exactly as rendered.
func start(t *testing.T, guarded bool) *world {
	if guarded {
		return startWith(t, "APRON_DELETE_GUARD_RENDER", true)
	}
	return startWith(t, "APRON_GATED_RENDER", false)
}

// startWith runs the controller on the sets of the render named by the environment variable setsEnv (with the delete guard's
// objects from it when guarded).
func startWith(t *testing.T, setsEnv string, guarded bool) *world {
	need := []string{"KUBEBUILDER_ASSETS", "APRON_GATED_RENDER", "APRON_GATED_HANDOVER_RENDER"}
	if !has(need, setsEnv) {
		need = append(need, setsEnv)
	}
	for _, e := range need {
		if os.Getenv(e) == "" {
			if os.Getenv("APRON_REQUIRE_ENVTEST") == "1" {
				t.Fatalf("APRON_REQUIRE_ENVTEST=1 but %s is unset", e)
			}
			t.Skipf("set %s (tests/run.sh does)", strings.Join(need, ", "))
		}
	}
	log.SetLevel(log.WarnLevel)
	ctrl.SetLogger(logr.Discard())
	w := &world{t: t, repo: &tenantsRepo{files: map[string]string{}}}
	setsRender := os.Getenv(setsEnv)
	w.sets = setsFrom(t, setsRender)
	w.hsets = setsFrom(t, os.Getenv("APRON_GATED_HANDOVER_RENDER"))

	env := &envtest.Environment{CRDs: argoCRDs(t), ErrorIfCRDPathMissing: true}
	cfg, err := env.Start()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = env.Stop() })
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	w.ctx = ctx

	scheme := runtime.NewScheme()
	_ = clientgoscheme.AddToScheme(scheme)
	_ = argov1alpha1.AddToScheme(scheme)
	w.c, err = client.New(cfg, client.Options{Scheme: scheme})
	if err != nil {
		t.Fatal(err)
	}
	ctrlCfg := cfg
	if guarded {
		guard := guardObjects(t, setsRender)
		user := guardUser(t, guard)
		// system:masters: RBAC is not what is under test, admission is (it applies to system:masters too).
		u, err := env.AddUser(envtest.User{Name: user, Groups: []string{"system:masters"}}, nil)
		if err != nil {
			t.Fatal(err)
		}
		ctrlCfg = u.Config()
		for _, o := range guard {
			if err := w.c.Create(ctx, o); err != nil {
				t.Fatal(err)
			}
		}
	}
	w.ctrl, err = client.New(ctrlCfg, client.Options{Scheme: scheme})
	if err != nil {
		t.Fatal(err)
	}
	for _, o := range []client.Object{
		&corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: ns}},
		&corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: "argocd-cm", Namespace: ns, Labels: map[string]string{"app.kubernetes.io/part-of": "argocd"}}},
		&corev1.Secret{ObjectMeta: metav1.ObjectMeta{Name: "argocd-secret", Namespace: ns, Labels: map[string]string{"app.kubernetes.io/part-of": "argocd"}}},
	} {
		if err := w.c.Create(ctx, o); err != nil {
			t.Fatal(err)
		}
	}
	for _, app := range []string{"shop", "pay"} {
		p := &argov1alpha1.AppProject{ObjectMeta: metav1.ObjectMeta{Name: app, Namespace: ns},
			Spec: argov1alpha1.AppProjectSpec{SourceRepos: []string{"*"}, Destinations: []argov1alpha1.ApplicationDestination{{Server: "*", Namespace: "*"}}}}
		if err := w.c.Create(ctx, p); err != nil {
			t.Fatal(err)
		}
	}

	// SkipNameValidation: TestGatedSet and TestDeleteGuard each start a manager with the same controller in one process.
	skip := true
	mgr, err := ctrl.NewManager(ctrlCfg, ctrl.Options{Scheme: scheme, Metrics: metricsserver.Options{BindAddress: "0"}, HealthProbeBindAddress: "0",
		Controller: config.Controller{SkipNameValidation: &skip}})
	if err != nil {
		t.Fatal(err)
	}
	k8s := kubernetes.NewForConfigOrDie(ctrlCfg)
	argoDB := db.NewDB(ns, settings.NewSettingsManager(ctx, k8s, ns), k8s)
	informer, err := settings.NewClusterInformer(k8s, ns)
	if err != nil {
		t.Fatal(err)
	}
	go informer.Run(ctx.Done())
	r := &controllers.ApplicationSetReconciler{
		Generators:               map[string]generators.Generator{"Git": generators.NewGitGenerator(w.repo, ns)},
		Client:                   mgr.GetClient(),
		Scheme:                   mgr.GetScheme(),
		Recorder:                 mgr.GetEventRecorderFor("applicationset-controller"), //nolint:staticcheck // what the controller's own main uses
		Renderer:                 &utils.Render{},
		Policy:                   argov1alpha1.ApplicationsSyncPolicySync, // the controller's default (no applicationsetcontroller.policy) ...
		EnablePolicyOverride:     true,                                    // ... with the override on, as the default flags give it
		KubeClientset:            k8s,
		ArgoDB:                   argoDB,
		ArgoCDNamespace:          ns,
		ApplicationSetNamespaces: []string{ns},
		Metrics:                  appsetmetrics.NewFakeAppsetMetrics(),
		ClusterInformer:          informer,
	}
	if err := r.SetupWithManager(mgr, false, 1); err != nil {
		t.Fatal(err)
	}
	go func() { _ = mgr.Start(ctx) }()
	return w
}

// apply creates or replaces the ApplicationSet (as the tenant-onboarding Application's sync would) and asks for a refresh.
// The controller writes the set too (it removes the refresh annotation at the end of a reconcile), so an Update can meet a
// newer resourceVersion: read again and retry, as kubectl apply would.
func (w *world) apply(as *argov1alpha1.ApplicationSet) {
	w.t.Helper()
	err := retry.RetryOnConflict(retry.DefaultRetry, func() error {
		cur := &argov1alpha1.ApplicationSet{}
		err := w.c.Get(w.ctx, types.NamespacedName{Namespace: ns, Name: as.Name}, cur)
		want := as.DeepCopy()
		want.Namespace = ns
		if want.Annotations == nil {
			want.Annotations = map[string]string{}
		}
		want.Annotations[common.AnnotationApplicationSetRefresh] = "true"
		switch {
		case apierrors.IsNotFound(err):
			return w.c.Create(w.ctx, want)
		case err != nil:
			return err
		default:
			want.ResourceVersion = cur.ResourceVersion
			return w.c.Update(w.ctx, want)
		}
	})
	if err != nil {
		w.t.Fatal(err)
	}
}

// refresh makes both sets read the tenants repo again (a git webhook does the same on a cluster).
func (w *world) refresh() {
	w.t.Helper()
	for _, n := range []string{tenantSet, gatedSet} {
		p := []byte(fmt.Sprintf(`{"metadata":{"annotations":{%q:"true"}}}`, common.AnnotationApplicationSetRefresh))
		if err := w.c.Patch(w.ctx, &argov1alpha1.ApplicationSet{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: n}}, client.RawPatch(types.MergePatchType, p)); err != nil {
			w.t.Fatal(err)
		}
	}
}

func (w *world) app(name string) *argov1alpha1.Application {
	a := &argov1alpha1.Application{}
	if err := w.c.Get(w.ctx, types.NamespacedName{Namespace: ns, Name: name}, a); err != nil {
		if apierrors.IsNotFound(err) {
			return nil
		}
		w.t.Fatal(err)
	}
	return a
}

func owner(a *argov1alpha1.Application) string {
	if o := metav1.GetControllerOf(a); o != nil {
		return o.Name
	}
	return ""
}

func has(list []string, s string) bool {
	for _, x := range list {
		if x == s {
			return true
		}
	}
	return false
}

// eventually polls cond for up to 30 s; the controller reconciles within a second or two of a change.
func (w *world) eventually(what string, cond func() (bool, string)) {
	w.t.Helper()
	var last string
	for i := 0; i < 150; i++ {
		ok, why := cond()
		if ok {
			return
		}
		last = why
		time.Sleep(200 * time.Millisecond)
	}
	w.t.Fatalf("%s: not reached in 30s: %s", what, last)
}

// eventuallyRefreshing is eventually, but re-applies the sets' refresh annotation about every 5 s while it waits: a refresh
// that lands during a reconcile already in flight can be consumed without a second generation (I-93).
func (w *world) eventuallyRefreshing(what string, cond func() (bool, string)) {
	w.t.Helper()
	var last string
	for i := 0; i < 150; i++ {
		ok, why := cond()
		if ok {
			return
		}
		last = why
		if i%25 == 24 {
			w.refresh()
		}
		time.Sleep(200 * time.Millisecond)
	}
	w.t.Fatalf("%s: not reached in 30s: %s", what, last)
}

// steady checks cond holds for the whole of d (several reconciles), to show the controller does NOT do something.
func (w *world) steady(what string, d time.Duration, cond func() (bool, string)) {
	w.t.Helper()
	end := time.Now().Add(d)
	for time.Now().Before(end) {
		if ok, why := cond(); !ok {
			w.t.Fatalf("%s: %s", what, why)
		}
		time.Sleep(200 * time.Millisecond)
	}
}

func (w *world) setCondition(set string) string {
	as := &argov1alpha1.ApplicationSet{}
	if err := w.c.Get(w.ctx, types.NamespacedName{Namespace: ns, Name: set}, as); err != nil {
		return err.Error()
	}
	var b bytes.Buffer
	for _, c := range as.Status.Conditions {
		if c.Type == argov1alpha1.ApplicationSetConditionErrorOccurred && c.Status == argov1alpha1.ApplicationSetConditionStatusTrue {
			b.WriteString(c.Message)
		}
	}
	return b.String()
}

// observed is the handover's "the window is in force" check (README "Gated environments", step 1): it sets the set's refresh
// annotation and waits for the controller to remove it. The annotation is removed only at the very end of a reconcile, past its
// create, update and delete steps (the RefreshRequired branch; updateResourcesStatus re-reads the set just before, so the
// remover may be a reconcile that started earlier), and the workqueue never runs two reconciles of one set at once. So once the
// annotation is gone, no reconcile that read the set before the window opened can still reach its delete step. (The in-memory
// tenants repo has no revision cache; on a cluster the README's step 2 also waits out the repo-server's.)
func (w *world) observed(set string) {
	w.t.Helper()
	p := []byte(fmt.Sprintf(`{"metadata":{"annotations":{%q:"true"}}}`, common.AnnotationApplicationSetRefresh))
	if err := w.c.Patch(w.ctx, &argov1alpha1.ApplicationSet{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: set}}, client.RawPatch(types.MergePatchType, p)); err != nil {
		w.t.Fatal(err)
	}
	w.eventually(set+": a reconcile after the window opened", func() (bool, string) {
		as := &argov1alpha1.ApplicationSet{}
		if err := w.c.Get(w.ctx, types.NamespacedName{Namespace: ns, Name: set}, as); err != nil {
			return false, err.Error()
		}
		if as.Spec.SyncPolicy == nil || as.Spec.SyncPolicy.ApplicationsSync == nil || *as.Spec.SyncPolicy.ApplicationsSync != argov1alpha1.ApplicationsSyncPolicyCreateUpdate {
			return false, "the window is not on the set"
		}
		_, pending := as.Annotations[common.AnnotationApplicationSetRefresh]
		return !pending, "the refresh annotation is still on the set"
	})
}

// reconciled sets the set's refresh annotation and waits for the controller to remove it: a whole reconcile of the set
// (create, update and delete steps) ran after the call (see observed).
func (w *world) reconciled(set string) {
	w.t.Helper()
	p := []byte(fmt.Sprintf(`{"metadata":{"annotations":{%q:"true"}}}`, common.AnnotationApplicationSetRefresh))
	if err := w.c.Patch(w.ctx, &argov1alpha1.ApplicationSet{ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: set}}, client.RawPatch(types.MergePatchType, p)); err != nil {
		w.t.Fatal(err)
	}
	w.eventually(set+": a reconcile after the change", func() (bool, string) {
		as := &argov1alpha1.ApplicationSet{}
		if err := w.c.Get(w.ctx, types.NamespacedName{Namespace: ns, Name: set}, as); err != nil {
			return false, err.Error()
		}
		_, pending := as.Annotations[common.AnnotationApplicationSetRefresh]
		return !pending, "the refresh annotation is still on the set"
	})
}

// carrier is the source the Clearance agent builds its plugin source on: the first git source (clearance v0.54.0
// providers/argocd/agent/optin.go, carrier). It must be the app's gitops repository (see the template's comment).
func carrier(srcs argov1alpha1.ApplicationSources) string {
	for _, s := range srcs {
		if s.Chart == "" && s.RepoURL != "" && !strings.HasPrefix(s.RepoURL, "oci://") {
			return s.RepoURL
		}
	}
	return ""
}

// carrierPath is the path the agent copies from the carrier into its plugin source (clearance providers/argocd/agent
// optin.go, carrier and desiredSource). Argo CD refuses a multi-source entry with no path, chart or ref (util/argo/argo.go
// validateSourcePermissions), and the plugin source has neither chart nor ref, so this must not be empty (I-82).
func carrierPath(srcs argov1alpha1.ApplicationSources) string {
	for _, s := range srcs {
		if s.Chart == "" && s.RepoURL != "" && !strings.HasPrefix(s.RepoURL, "oci://") {
			return s.Path
		}
	}
	return ""
}

func gitopsRepo(app string) string { return "https://example.test/gitops-" + app }

const chartRepo = "https://example.test/charts.git"

func live(w *world, name, wantOwner string, uid types.UID) func() (bool, string) {
	return func() (bool, string) {
		a := w.app(name)
		switch {
		case a == nil:
			return false, name + " is gone"
		case a.DeletionTimestamp != nil:
			return false, name + " is being deleted"
		case uid != "" && a.UID != uid:
			return false, name + " was deleted and created again (uid changed)"
		case owner(a) != wantOwner:
			return false, fmt.Sprintf("%s is owned by %q, want %q", name, owner(a), wantOwner)
		}
		return true, ""
	}
}

// seed writes the environments both tests start from and applies the ordinary (no window) sets.
func seed(w *world) {
	// shop-dev: no clearanceGate; shop-prod: clearanceGate: true (what Airframe writes); pay-dev: clearanceGate: false
	// (Airframe never writes it, but the selector must still send it to tenant-onboarding).
	w.repo.set("tenants/shop/dev/identity.yaml", identity("shop", "dev", ""))
	w.repo.set("tenants/shop/prod/identity.yaml", identity("shop", "prod", "clearanceGate: true\n"))
	w.repo.set("tenants/pay/dev/identity.yaml", identity("pay", "dev", "clearanceGate: false\n"))
	// pay-prod: gated, with the configMapGenerator source (the templatePatch's three-source variant).
	w.repo.set("tenants/pay/prod/identity.yaml", identity("pay", "prod", "clearanceGate: true\nconfigMapGenerator: true\n"))
	w.apply(w.sets[tenantSet])
	w.apply(w.sets[gatedSet])
}

// optedIn: the opt-in annotation is "true" under both prefixes. notOptedIn: it is there under neither.
func optedIn(a *argov1alpha1.Application) bool {
	return a.Annotations[protect] == "true" && a.Annotations[protectDomain] == "true"
}

func notOptedIn(a *argov1alpha1.Application) bool {
	_, legacy := a.Annotations[protect]
	_, domain := a.Annotations[protectDomain]
	return !legacy && !domain
}

// agentSwitch does what the agent does when it switches an Application: one patch of the sources and its marker annotation
// (under both prefixes, as at migration step 2, so the tests see each one preserved).
// The plugin source's `sources` parameter holds the Application's spec.sources as the API server returned them (clearance
// v0.69.1 internal/providers/argocd/agent: kubeapi.go reads spec.sources as raw JSON, optin.go desiredSource stores
// json.Marshal of them), and `switched` the marker's other half.
func (w *world) agentSwitch(name string) {
	a := w.app(name)
	stored := w.liveSources(name)
	patch := map[string]any{
		"metadata": map[string]any{"annotations": map[string]string{switched: "sources", switchedDomain: "sources"}},
		"spec": map[string]any{"sources": []any{map[string]any{"repoURL": carrier(a.Spec.Sources), "path": carrierPath(a.Spec.Sources),
			"targetRevision": "main", "plugin": map[string]any{"name": "clearance", "parameters": []any{
				map[string]any{"name": "sources", "string": string(stored)}, map[string]any{"name": "switched", "string": "sources"}}}}}},
	}
	b, _ := json.Marshal(patch)
	if err := w.c.Patch(w.ctx, a, client.RawPatch(types.MergePatchType, b)); err != nil {
		w.t.Fatal(err)
	}
}

// onPlugin: the Application is on the agent's plugin source and keeps the switched marker under both prefixes.
func (w *world) onPlugin(name string) func() (bool, string) {
	return func() (bool, string) {
		a := w.app(name)
		if a == nil || len(a.Spec.Sources) != 1 || a.Spec.Sources[0].Plugin == nil {
			return false, fmt.Sprintf("%s is not on the plugin source", name)
		}
		if a.Annotations[switched] != "sources" || a.Annotations[switchedDomain] != "sources" {
			return false, fmt.Sprintf("%s lost the switched marker: %v", name, a.Annotations)
		}
		return true, ""
	}
}

// liveSources is the Application's spec.sources exactly as the API server returns them (not through Argo CD's Go types): what
// the agent reads and, at its switch, stores in the plugin's `sources` parameter.
func (w *world) liveSources(name string) json.RawMessage {
	w.t.Helper()
	u := &unstructured.Unstructured{}
	u.SetAPIVersion("argoproj.io/v1alpha1")
	u.SetKind("Application")
	if err := w.c.Get(w.ctx, types.NamespacedName{Namespace: ns, Name: name}, u); err != nil {
		w.t.Fatal(err)
	}
	srcs, ok, err := unstructured.NestedSlice(u.Object, "spec", "sources")
	if err != nil || !ok {
		w.t.Fatalf("%s: no spec.sources (%v)", name, err)
	}
	b, err := json.Marshal(srcs)
	if err != nil {
		w.t.Fatal(err)
	}
	return b
}

// storedSources is the `sources` parameter of the Application's plugin source (set by agentSwitch, as by the agent).
func (w *world) storedSources(name string) string {
	a := w.app(name)
	if a == nil || len(a.Spec.Sources) != 1 || a.Spec.Sources[0].Plugin == nil {
		w.t.Fatalf("%s is not on the plugin source", name)
	}
	for _, p := range a.Spec.Sources[0].Plugin.Parameters {
		if p.Name == "sources" && p.String_ != nil {
			return *p.String_
		}
	}
	w.t.Fatalf("%s: the plugin source has no sources parameter", name)
	return ""
}

// sameJSON is the agent's comparison of the annotation with the `sources` parameter (clearance v0.69.1
// internal/providers/argocd/agent/parentsource.go, followParent and sameJSONNumbers): both decoded with numbers kept as
// written, then compared deeply. Key order and whitespace do not count; a field present in one and absent in the other does.
func sameJSON(a, b []byte) bool {
	decode := func(raw []byte) (any, bool) {
		d := json.NewDecoder(bytes.NewReader(raw))
		d.UseNumber()
		var v any
		return v, d.Decode(&v) == nil
	}
	x, ok1 := decode(a)
	y, ok2 := decode(b)
	return ok1 && ok2 && reflect.DeepEqual(x, y)
}

// parentSourceIs: the Application's parent-source annotation is a value the agent accepts (a JSON array of one or more
// objects, at most 64 KiB, with a git source to carry the plugin and no plugin source: clearance v0.69.1 parentsource.go
// ParseParentSource) and equals want as the agent compares them.
func (w *world) parentSourceIs(name string, want func() []byte) func() (bool, string) {
	return func() (bool, string) {
		a := w.app(name)
		if a == nil {
			return false, name + " is gone"
		}
		v, ok := a.Annotations[parentSource]
		if !ok {
			return false, name + " has no " + parentSource + " annotation"
		}
		var srcs []map[string]any
		if len(v) > 64<<10 || json.Unmarshal([]byte(v), &srcs) != nil || len(srcs) == 0 {
			return false, fmt.Sprintf("%s: the annotation is not a JSON array of one or more objects (or is over 64 KiB): %s", name, v)
		}
		var typed argov1alpha1.ApplicationSources
		if err := json.Unmarshal([]byte(v), &typed); err != nil {
			return false, fmt.Sprintf("%s: the annotation is not Argo CD sources: %v", name, err)
		}
		for _, s := range typed {
			if s.Plugin != nil {
				return false, name + ": the annotation names a plugin source"
			}
		}
		if carrier(typed) == "" {
			return false, name + ": the annotation has no git source to carry the plugin"
		}
		got := want()
		return sameJSON([]byte(v), got), fmt.Sprintf("%s: annotation\n  %s\nwant\n  %s", name, v, got)
	}
}

// parentSourceMatchesSpec: the annotation equals the Application's own spec.sources as stored, so an agent that switched it now
// would store a `sources` parameter equal to the annotation and, on its next pass, write nothing.
func (w *world) parentSourceMatchesSpec(name string) func() (bool, string) {
	return w.parentSourceIs(name, func() []byte { return w.liveSources(name) })
}

// handoverInto is the W-43 handover of shop-dev, tenant-onboarding to tenant-onboarding-gated: the window, the flip, the
// ownership move (README "Gated environments"). Shared by TestGatedSet and TestDeleteGuard (the guard must not change it).
func handoverInto(t *testing.T, w *world) {
	uid := w.app("shop-dev").UID
	w.apply(w.hsets[tenantSet])
	w.apply(w.hsets[gatedSet])
	w.observed(tenantSet)
	w.observed(gatedSet)
	w.repo.set("tenants/shop/dev/identity.yaml", identity("shop", "dev", "clearanceGate: true\n"))
	w.refresh()
	// tenant-onboarding stops generating it but, in the window, does not delete it; the gated set cannot take it yet.
	w.eventually("the gated set reports it cannot take shop-dev", func() (bool, string) {
		m := w.setCondition(gatedSet)
		return strings.Contains(m, "shop-dev") && strings.Contains(m, "already owned"), "condition: " + m
	})
	w.steady("shop-dev kept, still owned by tenant-onboarding", 5*time.Second, live(w, "shop-dev", tenantSet, uid))
	// Step 2's second wait, on tenant-onboarding only (the gated set's reconcile fails at "already owned" before it
	// clears the annotation): no tenant-onboarding reconcile that read the identities before the flip is still running.
	w.observed(tenantSet)
	// The operator step: drop tenant-onboarding's controller reference, guarded by a test of its uid.
	a := w.app("shop-dev")
	var tenantUID types.UID
	for _, o := range a.OwnerReferences {
		if o.Name == tenantSet {
			tenantUID = o.UID
		}
	}
	// The same patch puts the $appsrc source first with path . (the gated set's order and path, README step 3): the set's
	// ignore rule keeps the live sources on adoption, so without the move the agent's carrier would stay the chart
	// repository, and without the path the agent's plugin source would have none (I-82).
	jp := fmt.Sprintf(`[{"op":"test","path":"/metadata/ownerReferences/0/uid","value":%q},{"op":"test","path":"/spec/sources/1/ref","value":"appsrc"},`+
		`{"op":"add","path":"/spec/sources/1/path","value":"."},`+
		`{"op":"move","from":"/spec/sources/1","path":"/spec/sources/0"},{"op":"remove","path":"/metadata/ownerReferences/0"}]`, tenantUID)
	if err := w.c.Patch(w.ctx, a, client.RawPatch(types.JSONPatchType, []byte(jp))); err != nil {
		t.Fatal(err)
	}
	w.refresh()
	w.eventually("the gated set adopts shop-dev", live(w, "shop-dev", gatedSet, uid))
	w.observed(tenantSet) // step 4: one more reconcile of each set before the check
	w.observed(gatedSet)
	w.steady("shop-dev keeps the moved order under the gated set (carrier: its gitops repository)", 3*time.Second, func() (bool, string) {
		a := w.app("shop-dev")
		ok := len(a.Spec.Sources) == 2 && a.Spec.Sources[0].Ref == "appsrc" && a.Spec.Sources[0].RepoURL == gitopsRepo("shop") &&
			a.Spec.Sources[1].RepoURL == chartRepo && carrier(a.Spec.Sources) == gitopsRepo("shop") && carrierPath(a.Spec.Sources) == "."
		return ok, fmt.Sprintf("want [appsrc ref %s path ., chart %s], got %+v", gitopsRepo("shop"), chartRepo, a.Spec.Sources)
	})
	// The handed-over Application's sources are tenant-onboarding's, moved and given path . by the patch above: the gated set's
	// annotation describes exactly those, so the agent's switch of it would be followed by no rewrite.
	w.eventually("shop-dev: parent-source equals its adopted sources", w.parentSourceMatchesSpec("shop-dev"))
	w.eventually("shop-dev is opted in and lost the resources finalizer", func() (bool, string) {
		a := w.app("shop-dev")
		return optedIn(a) && !has(a.Finalizers, finalizer), fmt.Sprintf("annotations %v finalizers %v", a.Annotations, a.Finalizers)
	})
	// Close the window: back to the ordinary sets. Nothing is deleted, nothing changes owner.
	w.apply(w.sets[tenantSet])
	w.apply(w.sets[gatedSet])
	w.steady("after the window: shop-dev kept by the gated set", 5*time.Second, live(w, "shop-dev", gatedSet, uid))
	w.steady("after the window: shop-prod untouched", time.Second, live(w, "shop-prod", gatedSet, ""))
	if m := w.setCondition(gatedSet) + w.setCondition(tenantSet); m != "" {
		t.Fatalf("an error is left on a set: %s", m)
	}
}

// handoverBack hands shop-dev back to tenant-onboarding (the README's way out: the opt-out, then the ownership move).
func handoverBack(t *testing.T, w *world) {
	w.agentSwitch("shop-dev")
	uid := w.app("shop-dev").UID
	w.apply(w.hsets[tenantSet])
	w.apply(w.hsets[gatedSet])
	w.observed(tenantSet)
	w.observed(gatedSet)
	w.repo.set("tenants/shop/dev/identity.yaml", identity("shop", "dev", ""))
	w.refresh()
	w.eventually("tenant-onboarding reports it cannot take shop-dev", func() (bool, string) {
		m := w.setCondition(tenantSet)
		return strings.Contains(m, "shop-dev") && strings.Contains(m, "already owned"), "condition: " + m
	})
	w.observed(gatedSet) // the reverse of step 2's second wait: only the set that is not reporting the error
	w.steady("shop-dev kept by the gated set, nothing rewrites it", 3*time.Second, func() (bool, string) {
		if ok, why := live(w, "shop-dev", gatedSet, uid)(); !ok {
			return false, why
		}
		return w.onPlugin("shop-dev")()
	})
	// Nothing reconciles shop-dev now, so the operator's opt-out sticks: here the annotation is removed and, standing in for
	// the agent's own restore, the original sources are put back (on a cluster: wait for the agent to do both).
	a := w.app("shop-dev")
	if err := w.c.Patch(w.ctx, a, client.RawPatch(types.JSONPatchType, []byte(`[{"op":"remove","path":"/metadata/annotations/clearance.hangar.io~1protect"},{"op":"remove","path":"/metadata/annotations/clearancehq.dev~1protect"}]`))); err != nil {
		t.Fatal(err)
	}
	w.steady("the opt-out annotation removal is not reverted", 2*time.Second, func() (bool, string) {
		return notOptedIn(w.app("shop-dev")), "a protect annotation came back"
	})
	a = w.app("shop-dev")
	var gatedUID types.UID
	for _, o := range a.OwnerReferences {
		if o.Name == gatedSet {
			gatedUID = o.UID
		}
	}
	jp := fmt.Sprintf(`[{"op":"test","path":"/metadata/ownerReferences/0/uid","value":%q},{"op":"remove","path":"/metadata/ownerReferences/0"}]`, gatedUID)
	if err := w.c.Patch(w.ctx, a, client.RawPatch(types.JSONPatchType, []byte(jp))); err != nil {
		t.Fatal(err)
	}
	w.refresh()
	w.eventually("tenant-onboarding adopts shop-dev", live(w, "shop-dev", tenantSet, uid))
	w.observed(tenantSet)
	w.observed(gatedSet)
	w.eventually("shop-dev is back on its Helm sources with the resources finalizer", func() (bool, string) {
		a := w.app("shop-dev")
		return len(a.Spec.Sources) == 2 && a.Spec.Sources[0].Plugin == nil && a.Spec.Sources[0].RepoURL == chartRepo && has(a.Finalizers, finalizer) && a.Annotations[switched] == "" && a.Annotations[switchedDomain] == "",
			fmt.Sprintf("sources %d finalizers %v annotations %v", len(a.Spec.Sources), a.Finalizers, a.Annotations)
	})
	w.apply(w.sets[tenantSet])
	w.apply(w.sets[gatedSet])
	w.steady("after the window: shop-dev kept by tenant-onboarding", 5*time.Second, live(w, "shop-dev", tenantSet, uid))
}

func TestGatedSet(t *testing.T) {
	w := start(t, false)
	seed(w)

	t.Run("each environment is generated by exactly one set", func(t *testing.T) {
		w.t = t
		for name, want := range map[string]string{"shop-dev": tenantSet, "pay-dev": tenantSet, "shop-prod": gatedSet, "pay-prod": gatedSet} {
			w.eventually(name+" owned by "+want, live(w, name, want, ""))
		}
		w.steady("no set reports another's Application", 3*time.Second, func() (bool, string) {
			for _, s := range []string{tenantSet, gatedSet} {
				if m := w.setCondition(s); m != "" {
					return false, s + ": " + m
				}
			}
			return true, ""
		})
		var all argov1alpha1.ApplicationList
		if err := w.c.List(w.ctx, &all, client.InNamespace(ns)); err != nil {
			t.Fatal(err)
		}
		if len(all.Items) != 4 {
			t.Fatalf("want 4 Applications, got %d", len(all.Items))
		}
	})

	t.Run("only the gated set's Applications are opted in, and only they have no resources finalizer", func(t *testing.T) {
		w.t = t
		g, d := w.app("shop-prod"), w.app("shop-dev")
		if !optedIn(g) || has(g.Finalizers, finalizer) {
			t.Fatalf("shop-prod: annotations %v finalizers %v", g.Annotations, g.Finalizers)
		}
		if !notOptedIn(d) || !has(d.Finalizers, finalizer) {
			t.Fatalf("shop-dev: annotations %v finalizers %v", d.Annotations, d.Finalizers)
		}
		if g.Spec.Sources[0].Plugin != nil {
			t.Fatal("shop-prod was created on a plugin source: the agent would refuse to switch it")
		}
	})

	t.Run("a gated Application's carrier (first git source) is its gitops repository; tenant-onboarding's order is unchanged", func(t *testing.T) {
		w.t = t
		for _, c := range []struct{ name, app string }{{"shop-prod", "shop"}, {"pay-prod", "pay"}} {
			a := w.app(c.name)
			if got := carrier(a.Spec.Sources); got != gitopsRepo(c.app) {
				t.Fatalf("%s: the agent's carrier would be %q, want the gitops repository %q (sources %+v)", c.name, got, gitopsRepo(c.app), a.Spec.Sources)
			}
			if a.Spec.Sources[0].Ref != "appsrc" || a.Spec.Sources[1].RepoURL != chartRepo {
				t.Fatalf("%s: want [appsrc ref, chart, ...], got %+v", c.name, a.Spec.Sources)
			}
			// I-82: the carrier has `path: .`, so the agent's plugin source has a path (Argo CD refuses one without), and the
			// explicit directory source with exclude "*" keeps the now-generated $appsrc source empty.
			s0 := a.Spec.Sources[0]
			if carrierPath(a.Spec.Sources) != "." || s0.Directory == nil || s0.Directory.Exclude != "*" || s0.Directory.Recurse {
				t.Fatalf("%s: want the appsrc carrier at path . as a non-recursive directory excluding *, got %+v", c.name, s0)
			}
		}
		if p := w.app("pay-prod"); len(p.Spec.Sources) != 3 || !strings.HasSuffix(p.Spec.Sources[2].Path, "/prod/configmap") {
			t.Fatalf("pay-prod: want the configMapGenerator source third, got %+v", p.Spec.Sources)
		}
		d := w.app("shop-dev")
		if len(d.Spec.Sources) != 2 || d.Spec.Sources[0].RepoURL != chartRepo || d.Spec.Sources[1].Ref != "appsrc" || d.Spec.Sources[1].Path != "" {
			t.Fatalf("shop-dev (tenant-onboarding): want [chart, appsrc ref] as before, got %+v", d.Spec.Sources)
		}
	})

	// CF-19 (clearance v0.69.1): the annotation is what the agent follows once it has switched an Application. It must equal the
	// `sources` parameter the agent stored at the switch (the Application's spec.sources as the API server returned them) while
	// the parent has not changed, or the agent's first pass after the annotation appears would rewrite every switched
	// Application. Each case of the template: the default chart, the configMapGenerator source, a git chart from identity.yaml,
	// a registry chart, configMapGenerator: false, and a partial chart override (only targetRevision, written as a YAML number).
	t.Run("a gated Application's parent-source annotation equals its own stored sources; tenant-onboarding's carry none", func(t *testing.T) {
		w.t = t
		extra := map[string]string{
			"stage": "clearanceGate: true\nchart:\n  repoURL: https://example.test/other-charts.git\n  path: charts/other\n  targetRevision: v2.0.0\n",
			"qa":    "clearanceGate: true\nchart:\n  repoURL: oci://example.test/charts\n  chart: airframe-application\n  targetRevision: 1.2.3\n",
			"uat":   "clearanceGate: true\nconfigMapGenerator: false\nruntime: java\n",
			"perf":  "clearanceGate: true\nchart:\n  targetRevision: 1.5\n",
		}
		for env, body := range extra {
			w.repo.set("tenants/shop/"+env+"/identity.yaml", identity("shop", env, body))
		}
		w.refresh()
		names := []string{"shop-prod", "pay-prod", "shop-stage", "shop-qa", "shop-uat", "shop-perf"}
		for _, n := range names {
			w.eventuallyRefreshing(n+" owned by the gated set", live(w, n, gatedSet, ""))
			w.eventually(n+": parent-source equals its stored spec.sources", w.parentSourceMatchesSpec(n))
		}
		// The shape, written out once: the same sources in the same order, empty fields absent, every value a string.
		w.eventually("shop-prod: parent-source is the template's sources", w.parentSourceIs("shop-prod", func() []byte {
			return []byte(`[{"repoURL":"https://example.test/gitops-shop","targetRevision":"main","ref":"appsrc","path":".","directory":{"exclude":"*"}},` +
				`{"repoURL":"` + chartRepo + `","targetRevision":"v1.0.0","path":"charts/airframe-application","helm":{"ignoreMissingValueFiles":true,` +
				`"valueFiles":["$appsrc/hangar-dev/base.yaml","$appsrc/hangar-dev/prod/values.yaml","$appsrc/hangar-dev/prod/release.yaml"],` +
				`"valuesObject":{"appName":"shop","cluster":"hangar-dev","envName":"prod","namespace":{"labels":{"hangar.io/managed-secrets":"true"}},` +
				`"observability":{"namespace":"","instrumentation":"","runtime":""},"serviceNamespacePattern":"{type}-{app}-{env}"}}}]`)
		}))
		if a := w.app("shop-qa"); len(a.Spec.Sources) != 2 || a.Spec.Sources[1].Chart != "airframe-application" || a.Spec.Sources[1].Path != "" {
			t.Fatalf("shop-qa: want the registry chart with no path, got %+v", a.Spec.Sources)
		}
		if a := w.app("shop-perf"); a.Spec.Sources[1].TargetRevision != "1.5" || a.Spec.Sources[1].Path != "charts/airframe-application" {
			t.Fatalf("shop-perf: want targetRevision 1.5 on the default chart path, got %+v", a.Spec.Sources[1])
		}
		for _, n := range []string{"shop-dev", "pay-dev"} {
			if v, ok := w.app(n).Annotations[parentSource]; ok {
				t.Fatalf("%s (tenant-onboarding) carries %s: %s", n, parentSource, v)
			}
		}
		for env := range extra {
			w.repo.remove("tenants/shop/" + env + "/identity.yaml")
		}
		w.refresh()
		for env := range extra {
			n := "shop-" + env
			w.eventuallyRefreshing(n+" deleted again", func() (bool, string) { return w.app(n) == nil, n + " still exists" })
		}
	})

	t.Run("the gated set keeps the agent's switch (ignore rule and preservedFields)", func(t *testing.T) {
		w.t = t
		w.agentSwitch("shop-prod")
		w.reconciled(gatedSet) // a whole gated-set reconcile after the switch, then a few more
		w.refresh()
		w.steady("shop-prod stays switched across reconciles", 5*time.Second, w.onPlugin("shop-prod"))
		// The rollout property: with the parent unchanged, the annotation equals what the agent stored, so it writes nothing.
		w.steady("shop-prod: parent-source equals the stored sources parameter (no follow)", 2*time.Second,
			w.parentSourceIs("shop-prod", func() []byte { return []byte(w.storedSources("shop-prod")) }))
	})

	t.Run("a parent change reaches a switched Application's parent-source annotation, not its sources", func(t *testing.T) {
		w.t = t
		stored := w.storedSources("shop-prod")
		w.repo.set("tenants/shop/prod/identity.yaml", identity("shop", "prod", "clearanceGate: true\nchart:\n  targetRevision: v2.0.0\n"))
		w.refresh()
		w.eventuallyRefreshing("shop-prod: the annotation names the new chart revision", func() (bool, string) {
			v := w.app("shop-prod").Annotations[parentSource]
			return strings.Contains(v, `"targetRevision":"v2.0.0"`) && !sameJSON([]byte(v), []byte(stored)), "annotation: " + v
		})
		w.steady("shop-prod stays on the agent's plugin source, its stored sources unchanged", 3*time.Second, func() (bool, string) {
			if ok, why := w.onPlugin("shop-prod")(); !ok {
				return false, why
			}
			return w.storedSources("shop-prod") == stored, "the stored sources parameter changed"
		})
		w.repo.set("tenants/shop/prod/identity.yaml", identity("shop", "prod", "clearanceGate: true\n"))
		w.refresh()
		w.eventuallyRefreshing("shop-prod: the annotation is back to the stored sources", w.parentSourceIs("shop-prod", func() []byte { return []byte(stored) }))
	})

	t.Run("tenant-onboarding has neither: a switch there is reverted", func(t *testing.T) {
		w.t = t
		w.agentSwitch("pay-dev")
		w.refresh()
		w.eventually("pay-dev back on its Helm sources, marker gone", func() (bool, string) {
			a := w.app("pay-dev")
			if len(a.Spec.Sources) == 2 && a.Spec.Sources[0].Plugin == nil && a.Annotations[switched] == "" && a.Annotations[switchedDomain] == "" {
				return true, ""
			}
			return false, fmt.Sprintf("sources %d, annotations %v", len(a.Spec.Sources), a.Annotations)
		})
	})

	// The handover, tenant-onboarding to tenant-onboarding-gated, for shop-dev: the window, the flip, the ownership move.
	t.Run("handover into the gated set keeps the Application", func(t *testing.T) {
		w.t = t
		handoverInto(t, w)
	})

	t.Run("handover back to tenant-onboarding keeps the Application", func(t *testing.T) {
		w.t = t
		handoverBack(t, w)
	})

	// Why the window exists: a bare flip of clearanceGate makes tenant-onboarding delete the Application, and its resources
	// finalizer would then delete the workload. Recorded so a change in Argo CD's behaviour shows up here.
	t.Run("a bare flip outside the window deletes the Application (the failure the handover avoids)", func(t *testing.T) {
		w.t = t
		w.repo.set("tenants/pay/dev/identity.yaml", identity("pay", "dev", "clearanceGate: true\n"))
		w.refresh()
		w.eventually("tenant-onboarding deletes pay-dev, finalizer still on (cascade)", func() (bool, string) {
			a := w.app("pay-dev")
			if a != nil && a.DeletionTimestamp != nil && has(a.Finalizers, finalizer) {
				return true, ""
			}
			return false, fmt.Sprintf("pay-dev: %+v", a)
		})
	})
}

// setError is the reason and message of the set's ErrorOccurred condition, empty when it has none.
func (w *world) setError(set string) (string, string) {
	as := &argov1alpha1.ApplicationSet{}
	if err := w.c.Get(w.ctx, types.NamespacedName{Namespace: ns, Name: set}, as); err != nil {
		return "", err.Error()
	}
	for _, c := range as.Status.Conditions {
		if c.Type == argov1alpha1.ApplicationSetConditionErrorOccurred && c.Status == argov1alpha1.ApplicationSetConditionStatusTrue {
			return c.Reason, c.Message
		}
	}
	return "", ""
}

// kept: the Application is the same object (uid), not being deleted, owned by wantOwner, and a tenant-onboarding one still
// carries the resources finalizer.
func kept(w *world, name, wantOwner string, uid types.UID) func() (bool, string) {
	return func() (bool, string) {
		if ok, why := live(w, name, wantOwner, uid)(); !ok {
			return false, why
		}
		if a := w.app(name); wantOwner == tenantSet && !has(a.Finalizers, finalizer) {
			return false, name + " lost the resources finalizer"
		}
		return true, ""
	}
}

func (w *world) noSetErrors() {
	w.t.Helper()
	w.refresh()
	w.eventually("no set reports an error", func() (bool, string) {
		for _, s := range []string{tenantSet, gatedSet} {
			if r, m := w.setError(s); r != "" || m != "" {
				return false, s + ": " + r + ": " + m
			}
		}
		return true, ""
	})
}

func plainApp(name string, owners []metav1.OwnerReference) *argov1alpha1.Application {
	return &argov1alpha1.Application{
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns, OwnerReferences: owners},
		Spec: argov1alpha1.ApplicationSpec{Project: "shop",
			Source:      &argov1alpha1.ApplicationSource{RepoURL: "https://example.test/a", Path: "x"},
			Destination: argov1alpha1.ApplicationDestination{Server: "https://kubernetes.default.svc", Namespace: "app-shop-x"}},
	}
}

// TestDeleteGuard: tenantOnboarding.deleteGuard (W-46 (d), hangar specs/plans/w46-clearancegate-flip-guard.md section 6) in
// Deny, with the real ApplicationSet controller running as the user the rendered guard names. A bare flip, either way, and a
// removed identity leave the Application where it is; the set reports DeleteApplicationError and still updates the others;
// the W-43 handover in both directions is unchanged; a person's delete, and the controller's delete of an Application the
// guard does not cover, go through.
func TestDeleteGuard(t *testing.T) {
	w := start(t, true)
	seed(w)
	for name, want := range map[string]string{"shop-dev": tenantSet, "pay-dev": tenantSet, "shop-prod": gatedSet, "pay-prod": gatedSet} {
		w.eventually(name+" owned by "+want, live(w, name, want, ""))
	}
	// The policy is in force once a server-side dry run of the controller's delete of a tenant Application is refused.
	w.eventually("the guard refuses the controller's delete (dry run)", func() (bool, string) {
		err := w.ctrl.Delete(w.ctx, w.app("shop-dev"), client.DryRunAll)
		return err != nil && strings.Contains(err.Error(), "may not delete tenant Application shop-dev"), fmt.Sprintf("dry-run delete: %v", err)
	})

	t.Run("a bare flip into the gated set keeps the Application; tenant-onboarding still updates the others", func(t *testing.T) {
		w.t = t
		uid := w.app("shop-dev").UID
		w.repo.set("tenants/shop/dev/identity.yaml", identity("shop", "dev", "clearanceGate: true\n"))
		w.repo.set("tenants/pay/dev/identity.yaml", identity("pay", "dev", "clearanceGate: false\nruntime: go\n"))
		w.refresh()
		w.eventually("tenant-onboarding reports DeleteApplicationError for shop-dev", func() (bool, string) {
			r, m := w.setError(tenantSet)
			return r == argov1alpha1.ApplicationSetReasonDeleteApplicationError && strings.Contains(m, "shop-dev"), r + ": " + m
		})
		w.steady("shop-dev kept (same uid, no deletionTimestamp, finalizer on, tenant-onboarding's)", 5*time.Second, kept(w, "shop-dev", tenantSet, uid))
		w.eventually("pay-dev still updated by tenant-onboarding (runtime go)", func() (bool, string) {
			a := w.app("pay-dev")
			if a == nil || a.Spec.Sources[0].Helm == nil || a.Spec.Sources[0].Helm.ValuesObject == nil {
				return false, "pay-dev has no valuesObject"
			}
			raw := string(a.Spec.Sources[0].Helm.ValuesObject.Raw)
			return strings.Contains(raw, `"runtime":"go"`), raw
		})
		// Recovery when the flip is not wanted: revert it; nothing moves.
		w.repo.set("tenants/shop/dev/identity.yaml", identity("shop", "dev", ""))
		w.repo.set("tenants/pay/dev/identity.yaml", identity("pay", "dev", "clearanceGate: false\n"))
		w.noSetErrors()
		w.steady("after the revert: shop-dev unchanged", time.Second, kept(w, "shop-dev", tenantSet, uid))
	})

	t.Run("a bare flip back out of the gated set keeps the Application", func(t *testing.T) {
		w.t = t
		uid := w.app("shop-prod").UID
		w.repo.set("tenants/shop/prod/identity.yaml", identity("shop", "prod", ""))
		w.refresh()
		w.eventually("tenant-onboarding-gated reports DeleteApplicationError for shop-prod", func() (bool, string) {
			r, m := w.setError(gatedSet)
			return r == argov1alpha1.ApplicationSetReasonDeleteApplicationError && strings.Contains(m, "shop-prod"), r + ": " + m
		})
		w.steady("shop-prod kept by the gated set", 5*time.Second, kept(w, "shop-prod", gatedSet, uid))
		w.repo.set("tenants/shop/prod/identity.yaml", identity("shop", "prod", "clearanceGate: true\n"))
		w.noSetErrors()
	})

	t.Run("handover into the gated set keeps the Application (guard on)", func(t *testing.T) {
		w.t = t
		handoverInto(t, w)
	})

	t.Run("handover back to tenant-onboarding keeps the Application (guard on)", func(t *testing.T) {
		w.t = t
		handoverBack(t, w)
	})

	t.Run("an identity removed: the controller may not delete, a person may", func(t *testing.T) {
		w.t = t
		uid := w.app("pay-dev").UID
		w.repo.remove("tenants/pay/dev/identity.yaml")
		w.refresh()
		w.eventually("tenant-onboarding reports DeleteApplicationError for pay-dev", func() (bool, string) {
			r, m := w.setError(tenantSet)
			return r == argov1alpha1.ApplicationSetReasonDeleteApplicationError && strings.Contains(m, "pay-dev"), r + ": " + m
		})
		w.steady("pay-dev kept", 3*time.Second, kept(w, "pay-dev", tenantSet, uid))
		// The operator removes the environment on purpose: deletes the Application (the admin's client, not the controller's).
		if err := w.c.Delete(w.ctx, w.app("pay-dev")); err != nil {
			t.Fatalf("a person's delete of pay-dev was refused: %v", err)
		}
		w.eventually("pay-dev is being deleted, finalizer on (the cascade)", func() (bool, string) {
			a := w.app("pay-dev")
			return a != nil && a.DeletionTimestamp != nil && has(a.Finalizers, finalizer), fmt.Sprintf("pay-dev: %+v", a)
		})
		// Standing in for Argo CD's application controller, which removes the finalizer once the workload is deleted.
		if err := w.c.Patch(w.ctx, w.app("pay-dev"), client.RawPatch(types.MergePatchType, []byte(`{"metadata":{"finalizers":null}}`))); err != nil {
			t.Fatal(err)
		}
		w.eventually("pay-dev is gone", func() (bool, string) { return w.app("pay-dev") == nil, "pay-dev still there" })
		w.noSetErrors()
	})

	t.Run("the controller may delete what the guard does not cover", func(t *testing.T) {
		w.t = t
		uid := types.UID("11111111-2222-3333-4444-555555555555")
		yes, no := true, false
		for _, c := range []struct {
			name   string
			owners []metav1.OwnerReference
		}{
			{"x-other-set", []metav1.OwnerReference{{APIVersion: "argoproj.io/v1alpha1", Kind: "ApplicationSet", Name: "pr-envs", UID: uid, Controller: &yes}}},
			{"x-no-owners", nil},
			{"x-no-controller-field", []metav1.OwnerReference{{APIVersion: "argoproj.io/v1alpha1", Kind: "ApplicationSet", Name: tenantSet, UID: uid}}},
			{"x-not-controller", []metav1.OwnerReference{{APIVersion: "argoproj.io/v1alpha1", Kind: "ApplicationSet", Name: gatedSet, UID: uid, Controller: &no}}},
		} {
			if err := w.c.Create(w.ctx, plainApp(c.name, c.owners)); err != nil {
				t.Fatal(err)
			}
			if err := w.ctrl.Delete(w.ctx, plainApp(c.name, nil)); err != nil {
				t.Fatalf("%s: the controller's delete was refused: %v", c.name, err)
			}
			w.eventually(c.name+" is gone", func() (bool, string) { return w.app(c.name) == nil, c.name + " still there" })
		}
		w.steady("the tenant Applications are untouched", time.Second, func() (bool, string) {
			for name, want := range map[string]string{"shop-dev": tenantSet, "shop-prod": gatedSet, "pay-prod": gatedSet} {
				if ok, why := live(w, name, want, "")(); !ok {
					return false, why
				}
			}
			return true, ""
		})
	})
}

// automated reports whether the Application has automated sync, and that the rest of its sync policy (retry) is intact.
func (w *world) automated(name string) (bool, string) {
	a := w.app(name)
	switch {
	case a == nil:
		return false, name + " is gone"
	case a.Spec.SyncPolicy == nil || a.Spec.SyncPolicy.Retry == nil:
		return false, name + " lost its sync policy's retry"
	}
	return a.Spec.SyncPolicy.Automated != nil, fmt.Sprintf("%s automated: %+v", name, a.Spec.SyncPolicy.Automated)
}

func (w *world) paused(name string) func() (bool, string) {
	return func() (bool, string) {
		on, why := w.automated(name)
		if strings.Contains(why, "lost") || strings.Contains(why, "gone") {
			return false, why
		}
		return !on, why
	}
}

func (w *world) syncing(name string) func() (bool, string) {
	return func() (bool, string) {
		on, why := w.automated(name)
		if !on {
			return false, why
		}
		a := w.app(name).Spec.SyncPolicy.Automated
		return a.Prune != nil && *a.Prune && a.SelfHeal != nil && *a.SelfHeal, why
	}
}

// withPausedRegex is the set with its templatePatch's syncPaused regex replaced (a re-render with another tenantOnboarding.syncPaused).
func withPausedRegex(t *testing.T, as *argov1alpha1.ApplicationSet, from, to string) *argov1alpha1.ApplicationSet {
	t.Helper()
	c := as.DeepCopy()
	if c.Spec.TemplatePatch == nil || !strings.Contains(*c.Spec.TemplatePatch, from) {
		t.Fatalf("%s: templatePatch has no %q", c.Name, from)
	}
	p := strings.Replace(*c.Spec.TemplatePatch, from, to, 1)
	c.Spec.TemplatePatch = &p
	return c
}

// TestMigrationWindow: the migration window off the static plugin (clearance.gate.migration) and the per-environment sync
// pause (tenantOnboarding.syncPaused), apron README "Migrating off the static plugin". The render (tests/run.sh, gate-window)
// has clearance.gate.apps [shop, pay] on the static plugin for */prod, the window open for shop only, and syncPaused
// {shop: [dev, prod, qa], pay: [prod]}.
func TestMigrationWindow(t *testing.T) {
	w := startWith(t, "APRON_WINDOW_RENDER", false)
	seed(w)
	// shop-qa: tenant-onboarding's configMapGenerator branch (not protected, so not on the plugin). Added after the sets
	// exist on purpose (a tenant env picked up later). A single refresh can be consumed by the reconcile already running
	// for the apply (annotation cleared, no second generation), so the waits below re-apply the refresh while they poll.
	w.repo.set("tenants/shop/qa/identity.yaml", identity("shop", "qa", "configMapGenerator: true\n"))
	w.refresh()
	want := map[string]string{"shop-dev": tenantSet, "shop-qa": tenantSet, "pay-dev": tenantSet, "shop-prod": gatedSet, "pay-prod": tenantSet}

	t.Run("the window moves only its apps: a held app with clearanceGate stays in tenant-onboarding, on the plugin", func(t *testing.T) {
		w.t = t
		for name, set := range want {
			w.eventuallyRefreshing(name+" owned by "+set, live(w, name, set, ""))
		}
		w.steady("no set reports an error", 3*time.Second, func() (bool, string) {
			for _, s := range []string{tenantSet, gatedSet} {
				if m := w.setCondition(s); m != "" {
					return false, s + ": " + m
				}
			}
			return true, ""
		})
		var all argov1alpha1.ApplicationList
		if err := w.c.List(w.ctx, &all, client.InNamespace(ns)); err != nil {
			t.Fatal(err)
		}
		if len(all.Items) != len(want) {
			t.Fatalf("want %d Applications, got %d", len(want), len(all.Items))
		}
		p := w.app("pay-prod")
		if len(p.Spec.Sources) != 1 || p.Spec.Sources[0].Plugin == nil || p.Spec.Sources[0].Plugin.Name != "clearance" {
			t.Fatalf("pay-prod (held): want the static plugin source, got %+v", p.Spec.Sources)
		}
		if !notOptedIn(p) || !has(p.Finalizers, finalizer) {
			t.Fatalf("pay-prod (held): want tenant-onboarding's Application, annotations %v finalizers %v", p.Annotations, p.Finalizers)
		}
		g := w.app("shop-prod")
		if !optedIn(g) || g.Spec.Sources[0].Ref != "appsrc" || g.Spec.Sources[0].Plugin != nil {
			t.Fatalf("shop-prod (window): want the gated set's Application on Helm sources, appsrc first; annotations %v sources %+v", g.Annotations, g.Spec.Sources)
		}
	})

	t.Run("a paused environment has no automated sync in every templatePatch branch; the others keep it", func(t *testing.T) {
		w.t = t
		for _, name := range []string{"pay-prod", "shop-prod", "shop-dev", "shop-qa"} { // plugin, gated {}, tenant {}, configMapGenerator
			w.eventuallyRefreshing(name+" paused", w.paused(name))
		}
		if q := w.app("shop-qa"); len(q.Spec.Sources) != 3 || !strings.HasSuffix(q.Spec.Sources[2].Path, "/qa/configmap") {
			t.Fatalf("shop-qa: the pause dropped the configMapGenerator source: %+v", q.Spec.Sources)
		}
		w.eventually("pay-dev syncing (prune, selfHeal)", w.syncing("pay-dev"))
		w.eventually("shop-prod (paused, gated): parent-source equals its stored sources", w.parentSourceMatchesSpec("shop-prod"))
		if v, ok := w.app("pay-prod").Annotations[parentSource]; ok {
			t.Fatalf("pay-prod (held in tenant-onboarding) carries %s: %s", parentSource, v)
		}
	})

	t.Run("pausing and resuming an existing Application", func(t *testing.T) {
		w.t = t
		uid := w.app("pay-dev").UID
		w.apply(withPausedRegex(t, w.sets[tenantSet], "^(shop/dev|", "^(pay/dev|shop/dev|"))
		w.refresh()
		w.eventually("pay-dev paused", w.paused("pay-dev"))
		w.apply(w.sets[tenantSet])
		w.refresh()
		w.eventually("pay-dev resumed", w.syncing("pay-dev"))
		w.steady("pay-dev is the same Application", time.Second, live(w, "pay-dev", tenantSet, uid))
	})
}
