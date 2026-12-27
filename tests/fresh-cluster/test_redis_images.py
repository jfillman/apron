"""Unit tests for tests/fresh-cluster/redis_images.py. No cluster, helm or network needed."""

import pathlib
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import redis_images as r  # noqa: E402


def workload(*images, init=()):
    return {"kind": "Deployment", "spec": {"template": {"spec": {
        "initContainers": [{"image": i} for i in init], "containers": [{"image": i} for i in images]}}}}


class RedisImages(unittest.TestCase):
    def test_finds_redis_by_repository_name(self):
        docs = [None, {"kind": "ConfigMap", "data": {}}, workload("quay.io/argoproj/argocd:v1", "registry.example:5000/library/redis:8-alpine")]
        self.assertEqual(r.redis_images(docs), {"registry.example:5000/library/redis:8-alpine"})

    def test_digest_and_init_container(self):
        self.assertEqual(r.redis_images([workload("a/b:1", init=["x/redis:8@sha256:abc"])]), {"x/redis:8@sha256:abc"})

    def test_other_images_named_like_redis_are_not_redis(self):
        self.assertEqual(r.redis_images([workload("oliver006/redis_exporter:v1", "redis/redisinsight:2")]), set())

    def test_chart_command_uses_what_the_application_names(self):
        app = {"metadata": {"name": "argocd-apps"}, "spec": {"destination": {"namespace": "ns"}, "source": {
            "chart": "argo-cd", "repoURL": "https://charts.invalid", "targetRevision": "9.1"}}}
        self.assertEqual(r.chart_command(app), ["helm", "template", "argocd-apps", "argo-cd", "--repo", "https://charts.invalid",
                                                "--version", "9.1", "--namespace", "ns", "-f", "-"])


if __name__ == "__main__":
    unittest.main()
