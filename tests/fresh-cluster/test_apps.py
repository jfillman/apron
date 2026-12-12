"""Unit tests for tests/fresh-cluster/apps.py, the fresh-cluster test's judge (AW-5). No cluster needed: a small render and
the Applications a cluster would report."""

import contextlib
import io
import os
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import apps  # noqa: E402


def application(name, path, automated=True, wave=None):
    ann = f"\n  annotations:\n    argocd.argoproj.io/sync-wave: \"{wave}\"" if wave is not None else ""
    pol = "\n  syncPolicy:\n    automated:\n      selfHeal: true" if automated else "\n  syncPolicy:\n    syncOptions: [CreateNamespace=true]"
    return (f"apiVersion: argoproj.io/v1alpha1\nkind: Application\nmetadata:\n  name: {name}\n  namespace: argocd{ann}\n"
            f"spec:\n  project: default\n  source: {{repoURL: https://example.invalid/o/r, path: {path}}}{pol}\n")


RENDER = {
    "root-app-of-apps.yaml": application("fresh-root", "."),
    "10-crds-operators/crossplane/application.yaml": application("crossplane", "x", automated=False),
    "10-crds-operators/cert-manager/application.yaml": application("cert-manager", "x", automated=False),
    "10-crds-operators/external-secrets/application.yaml": application("external-secrets", "x", automated=False),
    "40-observability/minio/application.yaml": application("minio", "x", automated=False),
    "00-bootstrap/cluster-registry/application.yaml": application("cluster-registry", "x", automated=False),
    "50-glidepath/sigstore-namespace/application.yaml": application("sigstore-namespace", "x", wave=-1),
    "50-glidepath/glidepath-control-plane/application.yaml": application("glidepath-control-plane", "x"),
    # a chart's template is not root-included, even when it is named application.yaml
    "02-argocd-apps/tenant-onboarding/chart/templates/application.yaml": "{{ not yaml }}: [",
}


def live(name, sync="Synced", health="Healthy", op=None, message="", resources=None, conditions=None):
    st = {"sync": {"status": sync}, "health": {"status": health}}
    if op:
        st["operationState"] = {"phase": op, "message": message, "syncResult": {"resources": resources or []}}
    if conditions:
        st["conditions"] = conditions
    return {"kind": "Application", "metadata": {"name": name, "namespace": "argocd"}, "status": st}


class Judge(unittest.TestCase):
    def setUp(self):
        apps.EXCUSED_SEEN.clear()
        self.dir = tempfile.TemporaryDirectory()
        for rel, text in RENDER.items():
            p = os.path.join(self.dir.name, rel)
            os.makedirs(os.path.dirname(p), exist_ok=True)
            with open(p, "w") as f:
                f.write(text)
        self.decl = apps.declared(self.dir.name)

    def tearDown(self):
        self.dir.cleanup()

    def healthy(self, *skip):
        return {"items": [live(n) for n in self.decl if n not in skip]}

    def test_declared_skips_chart_templates_and_keeps_the_root(self):
        self.assertEqual(sorted(self.decl), sorted(["fresh-root", "crossplane", "cert-manager", "external-secrets", "minio",
                                                    "cluster-registry", "sigstore-namespace", "glidepath-control-plane"]))

    def test_manual_order_is_after_up_md(self):
        self.assertEqual(apps.manual(self.decl), ["crossplane", "external-secrets", "cert-manager", "minio", "cluster-registry"])

    def test_every_app_synced_and_healthy_passes(self):
        failures, passed = apps.judge(self.decl, self.healthy())
        self.assertEqual((failures, passed), ([], len(self.decl)))

    def test_missing_namespace_names_the_app_and_its_sync_message(self):
        # Bug 2: with 50-glidepath/sigstore-namespace gone, glidepath-control-plane's PreSync hooks have no namespace.
        decl = {k: v for k, v in self.decl.items() if k != "sigstore-namespace"}
        items = self.healthy("sigstore-namespace", "glidepath-control-plane")["items"] + [live(
            "glidepath-control-plane", sync="OutOfSync", health="Missing", op="Failed",
            message="one or more synchronization tasks are not valid (retried 10 times).",
            resources=[{"kind": "Role", "namespace": "fulcio-system", "name": "fulcio-bootstrap", "status": "SyncFailed",
                        "message": 'namespaces "fulcio-system" not found'}])]
        failures, _ = apps.judge(decl, {"items": items})
        self.assertEqual([f[0] for f in failures], ["glidepath-control-plane"])
        out = io.StringIO()
        apps.report(failures, 0, out)
        first = out.getvalue().splitlines()[0]
        self.assertIn("FIRST FAILING APP: glidepath-control-plane: sync=OutOfSync health=Missing operation=Failed", first)
        self.assertIn('namespaces "fulcio-system" not found', first)
        self.assertIn("\n  glidepath-control-plane: ", out.getvalue())

    def test_a_declared_app_the_cluster_lacks_is_not_created(self):
        failures, _ = apps.judge(self.decl, self.healthy("minio"))
        self.assertEqual(failures, [("minio", "not created", "")])

    def test_first_failing_follows_sync_order(self):
        items = self.healthy("glidepath-control-plane", "sigstore-namespace")["items"] + [
            live("glidepath-control-plane", health="Degraded"), live("sigstore-namespace", health="Progressing")]
        failures, _ = apps.judge(self.decl, {"items": items})
        self.assertEqual([f[0] for f in failures], ["sigstore-namespace", "glidepath-control-plane"])  # wave -1 first

    def test_synced_and_healthy_after_a_failed_operation_still_fails(self):
        items = self.healthy("crossplane")["items"] + [live("crossplane", op="Failed", message="boom")]
        failures, _ = apps.judge(self.decl, {"items": items})
        self.assertEqual(failures[0][0], "crossplane")
        self.assertIn("boom", failures[0][2])

    def test_ci_unsyncable_app_is_skipped_but_must_exist(self):
        decl = {**self.decl, "check-rides": {"wave": 0, "manual": False, "path": "50-glidepath/check-rides/application.yaml",
                                             "kind": "Application"}}
        items = self.healthy()["items"] + [live("check-rides", sync="Unknown", health="Unknown", op="Failed")]
        with contextlib.redirect_stdout(io.StringIO()) as out:
            failures, _ = apps.judge(decl, {"items": items})
        self.assertEqual(failures, [])
        self.assertIn("skip check-rides", out.getvalue())
        failures, _ = apps.judge(decl, self.healthy())
        self.assertEqual([f[0] for f in failures], ["check-rides"])

    def test_a_generated_app_is_judged_too(self):
        items = self.healthy()["items"] + [live("tenant-shop-dev", sync="OutOfSync",
                                                conditions=[{"type": "ComparisonError", "message": "repo unreachable"}])]
        failures, _ = apps.judge(self.decl, {"items": items})
        self.assertEqual(failures, [("tenant-shop-dev", "sync=OutOfSync health=Healthy",
                                     "ComparisonError: repo unreachable")])

    def test_secret_store_dependent_app_is_excused_for_health_only(self):
        items = [i for i in self.healthy()["items"] if i["metadata"]["name"] != "glidepath-control-plane"]
        items.append(live("glidepath-control-plane", health="Degraded", op="Running"))
        down = {"items": items}
        failures, _ = apps.judge(self.decl, down)  # store Ready (or unknown): nothing excused
        self.assertEqual([f[0] for f in failures], ["glidepath-control-plane"])
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            failures, _ = apps.judge(self.decl, down, secret_store_down=True)
        self.assertEqual(failures, [])
        self.assertIn("excused glidepath-control-plane", out.getvalue())
        # a failed sync (the negative's fulcio-system) is never excused, nor is an app that is not Synced or not created
        items[-1] = live("glidepath-control-plane", sync="OutOfSync", health="Missing", op="Failed", message="namespace fulcio-system not found",
                          resources=[{"kind": "Role", "namespace": "fulcio-system", "name": "b", "status": "SyncFailed", "message": "ns not found"}])
        failures, _ = apps.judge(self.decl, {"items": items}, secret_store_down=True)
        self.assertEqual([f[0] for f in failures], ["glidepath-control-plane"])
        # an applied ExternalSecret waiting on the store (hookPhase Failed on a non-hook resource, as Argo CD 3.5 writes it) is
        # excused even when OutOfSync with operation Failed
        es = live("glidepath-control-plane", sync="OutOfSync", health="Degraded", op="Failed", message="retried",
                  resources=[{"kind": "ExternalSecret", "namespace": "x", "name": "e", "status": "Synced", "hookPhase": "Failed",
                              "message": "could not get secret data from provider"}])
        with contextlib.redirect_stdout(io.StringIO()):
            failures, _ = apps.judge(self.decl, {"items": items[:-1] + [es]}, secret_store_down=True)
        self.assertEqual(failures, [])
        failures, _ = apps.judge(self.decl, {"items": items[:-1]}, secret_store_down=True)
        self.assertEqual([f[1] for f in failures], ["not created"])

    def excused(self, app):
        items = [i for i in self.healthy()["items"] if i["metadata"]["name"] != "glidepath-control-plane"] + [app]
        with contextlib.redirect_stdout(io.StringIO()):
            failures, _ = apps.judge(self.decl, {"items": items}, secret_store_down=True)
        return failures == []

    def test_comparison_error_or_operation_error_is_never_excused(self):
        for cond_app in (live("glidepath-control-plane", health="Degraded",
                              conditions=[{"type": "ComparisonError", "message": "manifest generation failed"}]),
                         live("glidepath-control-plane", health="Degraded", op="Error", message="boom"),
                         live("glidepath-control-plane", sync="OutOfSync", health="Degraded", op="Failed", message="boom")):
            self.assertFalse(self.excused(cond_app))
        # an app whose sync never started (no operation at all) is never excused
        self.assertFalse(self.excused(live("glidepath-control-plane", sync="OutOfSync", health="Missing")))
        self.assertTrue(self.excused(live("glidepath-control-plane", health="Degraded", op="Succeeded")))

    def test_externalsecret_sync_failure_or_apply_error_is_never_excused(self):
        bad = {"kind": "ExternalSecret", "namespace": "x", "name": "e", "status": "SyncFailed", "message": "admission webhook denied"}
        self.assertFalse(self.excused(live("glidepath-control-plane", sync="OutOfSync", health="Degraded", op="Running", resources=[bad])))
        hook = {"kind": "ExternalSecret", "namespace": "x", "name": "e", "hookType": "PreSync", "hookPhase": "Failed", "message": "x"}
        self.assertFalse(self.excused(live("glidepath-control-plane", health="Degraded", op="Running", resources=[hook])))
        # Failed operation whose only ExternalSecret message is an apply error, not a store wait
        app = live("glidepath-control-plane", sync="OutOfSync", health="Degraded", op="Failed", message="x",
                   resources=[{"kind": "ExternalSecret", "status": "Synced", "hookPhase": "Failed", "message": "invalid spec: bad key"}])
        self.assertFalse(self.excused(app))
        # a failed hook (hookType set) is never excused
        hook2 = {"kind": "Job", "hookType": "PreSync", "hookType": "PreSync", "hookPhase": "Failed", "message": "x"}
        self.assertFalse(self.excused(live("glidepath-control-plane", health="Degraded", op="Running", resources=[hook2])))

    def test_externalsecret_store_wait_marked_sync_failed_is_excused_but_only_that(self):
        # crossplane-packages on a cluster with no secret provider (OPS-4): the ExternalSecrets are Degraded waiting on the store
        # and Argo CD records them SyncFailed with that health message
        wait = {"kind": "ExternalSecret", "namespace": "crossplane-system", "name": "provider-github-creds", "status": "SyncFailed",
                "message": "could not get secret data from provider"}
        app = live("glidepath-control-plane", sync="Synced", health="Degraded", op="Failed", message="retried 5 times", resources=[wait])
        self.assertTrue(self.excused(app))
        # ...but not beside any other failed resource, nor for an apply error, nor for a hook
        other = {"kind": "ClusterProviderConfig", "name": "default", "status": "SyncFailed", "message": "no matches for kind"}
        self.assertFalse(self.excused(live("glidepath-control-plane", sync="OutOfSync", health="Degraded", op="Failed", resources=[wait, other])))
        denied = {**wait, "message": "admission webhook denied"}
        self.assertFalse(self.excused(live("glidepath-control-plane", sync="OutOfSync", health="Degraded", op="Failed", resources=[denied])))
        hook = {**wait, "hookType": "PreSync"}
        self.assertFalse(self.excused(live("glidepath-control-plane", sync="OutOfSync", health="Degraded", op="Failed", resources=[hook])))
        # and without secret_store_down nothing is excused
        items = [i for i in self.healthy()["items"] if i["metadata"]["name"] != "glidepath-control-plane"] + [app]
        failures, _ = apps.judge(self.decl, {"items": items})
        self.assertEqual([f[0] for f in failures], ["glidepath-control-plane"])

    def test_the_two_required_objects_are_never_excused(self):
        self.assertFalse({"glidepath-catalog", "cdevents-broker-auth"} & set(apps.SECRET_STORE_DEPENDENT))


class LeftOut(unittest.TestCase):
    """The observability apps the test leaves out are an explicit list, and the render must drop exactly it (I-8)."""

    def test_exactly_the_list_passes(self):
        full = {n: {} for n in ("crossplane", "glidepath-control-plane", *apps.LEFT_OUT)}
        slim = {n: {} for n in ("crossplane", "glidepath-control-plane")}
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(apps.leftout(full, slim), 0)

    def test_a_missing_or_extra_drop_fails(self):
        base = ("crossplane", "glidepath-control-plane")
        full = {n: {} for n in (*base, *apps.LEFT_OUT)}
        out = io.StringIO()
        # the switch stopped dropping loki
        self.assertEqual(apps.leftout(full, {n: {} for n in (*base, "loki")}, out), 1)
        self.assertIn("loki", out.getvalue())
        # the switch dropped an app that is not observability
        out = io.StringIO()
        self.assertEqual(apps.leftout(full, {n: {} for n in ("crossplane",)}, out), 1)
        self.assertIn("glidepath-control-plane", out.getvalue())
        # an app of the slim render that the full one lacks
        self.assertEqual(apps.leftout({n: {} for n in (*base, *apps.LEFT_OUT)}, {n: {} for n in (*base, "extra")}, io.StringIO()), 1)

    def test_nothing_that_remains_is_left_out(self):
        self.assertFalse({"glidepath-catalog", "cdevents-broker-auth", "clearance", "glidepath-control-plane"} & set(apps.LEFT_OUT))


if __name__ == "__main__":
    unittest.main(verbosity=1)
