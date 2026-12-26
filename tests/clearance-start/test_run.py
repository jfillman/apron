#!/usr/bin/env python3
"""How tests/clearance-start/run.py judges what the core and `observe replay` answer. No docker and no network: a stub on PATH
plays the container.

  python3 tests/clearance-start/test_run.py
"""
import json
import os
import pathlib
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import run as cs  # noqa: E402

STUB = """#!/bin/sh
if [ "$1" = rm ]; then kill "$(cat "$STUB_LOG.pid")"; exit; fi
echo $$ >"$STUB_LOG.pid"
printf '%s\\n' "$*" >>"$STUB_LOG"
cat "$STUB_OUT"
[ -z "$STUB_HANG" ] || exec sleep 30
exit "$STUB_RC"
"""
IMAGE = "ghcr.io/acme/clearance@sha256:" + "a" * 64
FILES = {"/etc/clearance/bundles/hangar/bundle.json": json.dumps({"name": "hangar", "version": "1.2.0", "rules": []})}
RULES = "schema: clearance.observe-rules/v1\nname: observe-hangar\nversion: \"1\"\nnoise:\n- {name: n, shape: {when: 'true'}}\n"
LOADED = json.dumps({"level": "INFO", "msg": "policy bundle loaded", "bundle": "hangar"})
REFUSED = "core: core: loading the policy: decide: rule EX001: worst-case cost 120345 is over the limit 100000"


def serving(*bundles):
    return json.dumps({"level": "INFO", "msg": "clearance core serving", "bundles": list(bundles)})


class Judge(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.tmp = pathlib.Path(d.name)
        stub = self.tmp / "docker"
        stub.write_text(STUB)
        stub.chmod(0o755)
        env = {"PATH": f"{self.tmp}:{os.environ['PATH']}", "STUB_LOG": str(self.tmp / "log"), "STUB_OUT": str(self.tmp / "out")}
        p = mock.patch.dict(os.environ, env)
        p.start()
        self.addCleanup(p.stop)

    def answer(self, *lines, rc=0, hang=False):
        (self.tmp / "out").write_text("".join(line + "\n" for line in lines))
        os.environ.update(STUB_RC=str(rc), STUB_HANG="1" if hang else "")

    def core(self, **kw):
        return cs.check_core(IMAGE, {"CLEARANCE_BUNDLES": next(iter(FILES))}, FILES, self.tmp, **kw)

    def refused(self, text, fn, *a, **kw):
        with self.assertRaises(cs.Failed) as e:
            fn(*a, **kw)
        self.assertIn(text, str(e.exception))
        return str(e.exception)

    def test_core_that_serves_the_bundle_passes(self):
        self.answer("not json", LOADED, serving("hangar"), hang=True)
        self.assertEqual(self.core(timeout=10), serving("hangar"))
        cmd = (self.tmp / "log").read_text()
        self.assertIn(f"{IMAGE} core --memory", cmd)
        self.assertIn("--network none", cmd)

    def test_core_that_refuses_the_bundle_fails_with_its_output(self):
        self.answer(LOADED, REFUSED, rc=1)
        self.assertIn(REFUSED, self.refused("ended with exit code 1", self.core, timeout=10))

    def test_loaded_is_not_serving(self):
        self.answer(LOADED)
        self.refused("ended with exit code 0", self.core, timeout=10)

    def test_core_that_serves_without_the_bundle_fails(self):
        self.answer(serving("other"), hang=True)
        self.refused("serves without ['hangar']", self.core, timeout=10)

    def test_core_that_never_serves_fails_in_time(self):
        self.answer(LOADED, hang=True)
        t = time.monotonic()
        self.assertIn("policy bundle loaded", self.refused("within 1 s", self.core, timeout=1))
        self.assertLess(time.monotonic() - t, 10)

    def test_a_core_given_no_hangar_bundle_fails(self):
        self.refused("not given the bundle", cs.check_core, IMAGE, {}, {}, self.tmp)

    def test_rules_that_load_pass(self):
        self.answer("rule set observe-hangar@1 (abc): 0 events, 0 assessed, 0 not writes")
        self.assertIn("observe-hangar@1", cs.check_rules(IMAGE, RULES, self.tmp))

    def test_refused_rules_fail_with_the_reason(self):
        why = "observe replay: observe rules: noise.n: worst-case cost 20000 is over the cost limit 10000"
        self.answer(why, rc=1)
        self.assertIn(why, self.refused("refuses the rule set", cs.check_rules, IMAGE, RULES, self.tmp))

    def test_another_rule_set_fails(self):
        self.answer("rule set default@1 (abc): 0 events, 0 assessed, 0 not writes")
        self.refused("did not load observe-hangar@1", cs.check_rules, IMAGE, RULES, self.tmp)


class Inputs(unittest.TestCase):
    def docs(self, image=IMAGE, mount="/etc/clearance/bundles/hangar"):
        core = {"name": "core", "image": image, "args": ["core"], "volumeMounts": [{"name": "b", "mountPath": mount}],
                "env": [{"name": "CLEARANCE_BUNDLES", "value": next(iter(FILES))}, {"name": "CLEARANCE_ENV_LOWER_NAMES", "value": "dev"},
                        {"name": "CLEARANCE_DSN", "valueFrom": {}}, {"name": "CLEARANCE_LISTEN", "value": ":8080"}]}
        pod = {"containers": [core], "volumes": [{"name": "b", "configMap": {"name": "cm"}}]}
        return [{"kind": "Deployment", "spec": {"template": {"spec": pod}}}]

    def test_the_core_gets_the_mounted_bundle_and_only_policy_settings(self):
        image, env, files = cs.core_run(self.docs(), {"cm": {"bundle.json": "{}"}}, "sha256:" + "a" * 64)
        self.assertEqual((image, sorted(env), list(files.values())), (IMAGE, ["CLEARANCE_BUNDLES", "CLEARANCE_ENV_LOWER_NAMES"], ["{}"]))

    def test_an_image_other_than_the_pin_fails(self):
        with self.assertRaises(cs.Failed):
            cs.core_run(self.docs(image="ghcr.io/acme/clearance:v1"), {"cm": {"bundle.json": "{}"}}, "sha256:" + "a" * 64)

    def test_a_bundle_nothing_mounts_fails(self):
        with self.assertRaises(cs.Failed):
            cs.core_run(self.docs(mount="/elsewhere"), {"cm": {"bundle.json": "{}"}}, "sha256:" + "a" * 64)

    def test_the_faults_are_put_in(self):
        self.assertEqual(json.loads(cs.break_bundle(next(iter(FILES.values()))))["rules"][-1]["expr"], cs.TOO_COSTLY)
        self.assertIn("ex001-over-the-cost-limit", cs.break_rules(RULES))
        self.assertEqual(cs.TOO_COSTLY.count(".all("), 6)


if __name__ == "__main__":
    unittest.main()
