#!/usr/bin/env python3
"""hack/check_multiarch.py (AW-4): what it collects, and that it refuses an image that does not run on both architectures.

No network: the registries are replaced by fixtures, one manifest document per digest (--fixtures DIR/<64 hex>.json).
  python3 tests/multiarch/test_check_multiarch.py
"""
import contextlib
import io
import json
import os
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(ROOT, "hack"))
import check_multiarch as cm  # noqa: E402
from apronlib import ApronError  # noqa: E402

AMD = "a" * 64
MULTI = "b" * 64
SINGLE = "c" * 64
ARM_ONLY = "d" * 64


def index(*plats, attestations=True):
    ms = [{"mediaType": "application/vnd.oci.image.manifest.v1+json", "digest": "sha256:" + "0" * 64,
           "platform": {"os": p.split("/")[0], "architecture": p.split("/")[1]}} for p in plats]
    if attestations:  # buildx adds one attestation manifest per platform, as platform unknown/unknown
        ms += [{"digest": "sha256:" + "1" * 64, "platform": {"os": "unknown", "architecture": "unknown"}}]
    return {"schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json", "manifests": ms}


FIXTURES = {
    AMD: index("linux/amd64"),                                           # the bug-3 shape: one architecture
    MULTI: index("linux/amd64", "linux/arm64", "linux/arm/v7"),
    SINGLE: {"schemaVersion": 2, "config": {}, "layers": []},          # not an index at all
    ARM_ONLY: index("linux/arm64"),
}


class Tree:
    """A throwaway apron root whose templates pin the given digests, and the fixture dir that answers for them."""

    def __init__(self, test, digests, versions=""):
        self.tmp = tempfile.TemporaryDirectory()
        test.addCleanup(self.tmp.cleanup)
        self.root = os.path.join(self.tmp.name, "root")
        self.fix = os.path.join(self.tmp.name, "fix")
        os.makedirs(os.path.join(self.root, "templates", "x"))
        os.makedirs(self.fix)
        with open(os.path.join(self.root, "versions.yaml"), "w") as f:
            f.write("versions:\n  airframe: {catalog: v1}\n" + versions)
        with open(os.path.join(self.root, "templates", "x", "app.yaml"), "w") as f:
            for i, d in enumerate(digests):
                f.write(f"        image: @@REGISTRY_HOST@@/@@REGISTRY_OWNER@@/img{i}:v1@sha256:{d}\n")
        for d, doc in FIXTURES.items():
            with open(os.path.join(self.fix, d + ".json"), "w") as f:
                json.dump(doc, f)

    def run(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = cm.main(["--root", self.root, "--fixtures", self.fix, "--registry-owner", "acme"])
        return rc, out.getvalue(), err.getvalue()


class MultiArch(unittest.TestCase):
    def test_multi_arch_image_passes(self):
        rc, out, _ = Tree(self, [MULTI]).run()
        self.assertEqual(rc, 0, out)
        self.assertIn("ghcr.io/acme/img0@sha256:" + MULTI, out)  # tokens resolved, tag dropped

    def test_amd64_only_pin_fails_and_is_named(self):
        # Negative: the fixture image is an amd64-only index; the check must fail, naming the image, the missing platform and where it is pinned.
        rc, out, _ = Tree(self, [MULTI, AMD]).run()
        self.assertEqual(rc, 1, out)
        self.assertIn("ghcr.io/acme/img1@sha256:" + AMD, out)
        self.assertIn("lacks linux/arm64", out)
        self.assertIn("templates/x/app.yaml:2", out)
        self.assertIn("1 failing", out)

    def test_arm64_only_pin_fails(self):
        rc, out, _ = Tree(self, [ARM_ONLY]).run()
        self.assertEqual(rc, 1)
        self.assertIn("lacks linux/amd64", out)

    def test_single_manifest_is_not_an_index(self):
        rc, out, _ = Tree(self, [SINGLE]).run()
        self.assertEqual(rc, 1)
        self.assertIn("not an index", out)

    def test_an_unreadable_manifest_fails_rather_than_passes(self):
        t = Tree(self, [MULTI])
        os.remove(os.path.join(t.fix, MULTI + ".json"))
        rc, out, _ = t.run()
        self.assertEqual(rc, 1)
        self.assertIn("cannot read its manifest", out)

    def test_no_pins_is_an_error_not_a_pass(self):
        rc, _, err = Tree(self, []).run()
        self.assertEqual(rc, 1)
        self.assertIn("looking at nothing", err)

    def test_a_bare_digest_with_no_known_repository_is_refused(self):
        # Negative: a new `fooImageDigest` in versions.yaml cannot escape the check by being a digest with no image name.
        rc, _, err = Tree(self, [MULTI], versions="  clearance:\n    fooImageDigest: sha256:" + MULTI + "\n").run()
        self.assertEqual(rc, 1)
        self.assertIn("versions.clearance.fooImageDigest", err)
        self.assertIn("DIGEST_KEYS", err)

    def test_a_known_bare_digest_is_checked_as_its_repository(self):
        t = Tree(self, [MULTI], versions="  clearance:\n    slackImageDigest: sha256:" + AMD + "\n")
        rc, out, _ = t.run()
        self.assertEqual(rc, 1)
        self.assertIn("ghcr.io/acme/clearance-slack@sha256:" + AMD, out)

    def test_a_listed_unreadable_image_is_skipped_loudly_and_strict_fails_it(self):
        t = Tree(self, [MULTI])
        os.remove(os.path.join(t.fix, MULTI + ".json"))
        cm.UNREADABLE_OK["{host}/{owner}/img0"] = "private (test)"
        self.addCleanup(cm.UNREADABLE_OK.pop, "{host}/{owner}/img0")
        orig = cm.fetch

        def denied(ref, fixtures=None, tries=3):
            raise ApronError(f"{ref}: not found")
        cm.fetch = denied
        self.addCleanup(setattr, cm, "fetch", orig)
        rc, out, _ = t.run()
        self.assertEqual(rc, 0, out)
        self.assertIn("SKIP ghcr.io/acme/img0", out)
        self.assertIn("1 skipped", out)
        out2, err2 = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out2), contextlib.redirect_stderr(err2):
            rc2 = cm.main(["--root", t.root, "--fixtures", t.fix, "--registry-owner", "acme", "--strict"])
        self.assertEqual(rc2, 1)

    def test_a_retired_digest_is_skipped_only_in_its_allow_list_file(self):
        t = Tree(self, [MULTI])
        allow = "templates/30-policy/breakglass/policies.yaml"
        cm.RETIRED_DIGESTS["sha256:" + AMD] = (allow, "gone (test)")
        self.addCleanup(cm.RETIRED_DIGESTS.pop, "sha256:" + AMD)
        os.makedirs(os.path.dirname(os.path.join(t.root, allow)), exist_ok=True)
        with open(os.path.join(t.root, allow), "w") as f:
            f.write(f"      expression: \"['ghcr.io/acme/img0@sha256:{AMD}']\"\n")
        pins = cm.collect(t.root, owner="acme")
        self.assertNotIn("ghcr.io/acme/img0@sha256:" + AMD, pins)
        self.assertIn("ghcr.io/acme/img0@sha256:" + MULTI, pins)

    def test_a_retired_digest_pinned_in_a_workload_template_is_still_checked_and_fails(self):
        t = Tree(self, [MULTI])
        cm.RETIRED_DIGESTS["sha256:" + AMD] = ("templates/30-policy/breakglass/policies.yaml", "gone (test)")
        self.addCleanup(cm.RETIRED_DIGESTS.pop, "sha256:" + AMD)
        with open(os.path.join(t.root, "templates", "x", "app.yaml"), "a") as f:
            f.write(f"        image: ghcr.io/acme/img0@sha256:{AMD}\n")
        self.assertIn("ghcr.io/acme/img0@sha256:" + AMD, cm.collect(t.root, owner="acme"))
        os.remove(os.path.join(t.fix, AMD + ".json")) if os.path.exists(os.path.join(t.fix, AMD + ".json")) else None
        rc, out, _ = t.run()
        self.assertEqual(rc, 1, out)
        self.assertIn("FAIL ghcr.io/acme/img0@sha256:" + AMD, out)

    def test_an_unlisted_unreadable_image_still_fails(self):
        t = Tree(self, [MULTI])
        os.remove(os.path.join(t.fix, MULTI + ".json"))
        rc, out, _ = t.run()
        self.assertEqual(rc, 1)
        self.assertNotIn("SKIP", out)

    def test_a_single_label_registry_host_with_a_port_is_collected(self):
        t = Tree(self, [MULTI])
        with open(os.path.join(t.root, "templates", "x", "app.yaml"), "a") as f:
            f.write(f"        image: registry:5000/team/app:v2@sha256:{AMD}\n        image: localhost:5001/x@sha256:{AMD}\n")
        pins = cm.collect(t.root, owner="acme")
        self.assertIn("registry:5000/team/app@sha256:" + AMD, pins)
        self.assertIn("localhost:5001/x@sha256:" + AMD, pins)

    def test_owner_is_inferred_from_a_tag_plus_digest_pin(self):
        t = Tree(self, [MULTI], versions=f"  clearance:\n    cmp: ghcr.io/acme/clearance-cmp:1.0@sha256:{MULTI}\n    slackImageDigest: sha256:{MULTI}\n")
        self.assertEqual(cm.default_owner(t.root), "acme")
        self.assertIn("ghcr.io/acme/clearance-slack@sha256:" + MULTI, cm.collect(t.root))

    def test_an_exemption_names_the_full_repository(self):
        # the same image name under another owner is not exempt
        t = Tree(self, [MULTI])
        os.remove(os.path.join(t.fix, MULTI + ".json"))
        cm.UNREADABLE_OK["{host}/{owner}/img0"] = "private (test)"
        self.addCleanup(cm.UNREADABLE_OK.pop, "{host}/{owner}/img0")
        orig = cm.fetch
        cm.fetch = lambda ref, fixtures=None, tries=3: (_ for _ in ()).throw(ApronError(f"{ref}: not found"))
        self.addCleanup(setattr, cm, "fetch", orig)
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            rc = cm.main(["--root", t.root, "--fixtures", t.fix, "--registry-owner", "someone-else"])
        self.assertEqual(rc, 0)  # owner someone-else: ghcr.io/someone-else/img0 is the exempt one (tokens resolve to it)
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            with open(os.path.join(t.root, "templates", "x", "app.yaml"), "w") as f:
                f.write(f"        image: ghcr.io/other/img0:v1@sha256:{MULTI}\n")
            rc = cm.main(["--root", t.root, "--fixtures", t.fix, "--registry-owner", "someone-else"])
        self.assertEqual(rc, 1)  # ghcr.io/other/img0 is not ghcr.io/someone-else/img0

    def test_inline_and_leading_comments_are_not_pins_and_do_not_set_the_owner(self):
        t = Tree(self, [MULTI], versions=f"  # ghcr.io/other/old@sha256:{AMD}\n  clearance:\n    cmp: ghcr.io/acme/cmp@sha256:{MULTI} # was ghcr.io/other/cmp@sha256:{AMD}\n")
        pins = cm.collect(t.root)
        self.assertNotIn("ghcr.io/other/old@sha256:" + AMD, pins)
        self.assertNotIn("ghcr.io/other/cmp@sha256:" + AMD, pins)
        self.assertEqual(cm.default_owner(t.root), "acme")

    def test_a_hash_inside_a_quoted_string_is_not_a_comment(self):
        t = Tree(self, [MULTI])
        with open(os.path.join(t.root, "templates", "x", "app.yaml"), "a") as f:
            f.write(f'        c: [{{name: app, args: [" # diag"], image: ghcr.io/acme/q@sha256:{AMD}}}]\n')
        self.assertIn("ghcr.io/acme/q@sha256:" + AMD, cm.collect(t.root, owner="acme"))

    def test_localhost_without_a_port_is_collected(self):
        t = Tree(self, [MULTI])
        with open(os.path.join(t.root, "templates", "x", "app.yaml"), "a") as f:
            f.write(f"        image: localhost/team/app@sha256:{AMD}\n")
        self.assertIn("localhost/team/app@sha256:" + AMD, cm.collect(t.root, owner="acme"))

    def test_a_comment_is_not_a_pin(self):
        t = Tree(self, [MULTI])
        with open(os.path.join(t.root, "templates", "x", "app.yaml"), "a") as f:
            f.write(f"        # ghcr.io/acme/old@sha256:{AMD}\n")
        rc, out, _ = t.run()
        self.assertEqual(rc, 0, out)

    def test_the_real_tree_is_scanned_and_every_bare_digest_is_known(self):
        pins = cm.collect(ROOT)  # raises ApronError for a bare digest DIGEST_KEYS does not cover
        self.assertGreater(len(pins), 15)
        self.assertTrue(all("@@" not in p for p in pins), "a registry token was left in a pin")
        self.assertIn("quay.io/jetstack/trust-manager@sha256:", " ".join(pins))
        for dotted in cm.DIGEST_KEYS:
            with open(os.path.join(ROOT, "versions.yaml")) as f:
                self.assertIn(dotted.split(".")[-1], f.read(), f"DIGEST_KEYS names {dotted}, which versions.yaml no longer has")


if __name__ == "__main__":
    unittest.main(verbosity=2)
