#!/usr/bin/env python3
"""tests/fresh-cluster/redis_images.py DIR - the Redis images DIR's render runs, one reference per line.

Both Argo CD instances need Redis before anything syncs: the platform one (01-argocd-platform/install.yaml) and the apps one (the
argo-cd chart, at the version and with the values its rendered Application names). The references come from there, so a version
bump in the render is followed here by itself. Exits 1 when an instance names no Redis image. Needs helm and PyYAML.
"""
import subprocess
import sys

import yaml

INSTALL = "01-argocd-platform/install.yaml"
APPS = "01-argocd-platform/argocd-apps-install/application.yaml"


def redis_images(docs):
    """The images of every container whose repository is named redis, in the workloads of docs."""
    found = set()
    for doc in docs:
        pod = (((doc or {}).get("spec") or {}).get("template") or {}).get("spec") or {}
        for c in (pod.get("initContainers") or []) + (pod.get("containers") or []):
            image = c.get("image", "")
            if image.split("@")[0].rsplit("/", 1)[-1].split(":")[0] == "redis":
                found.add(image)
    return found


def chart_command(app):
    """helm template for the chart an Application names, reading its valuesObject on stdin."""
    src = app["spec"]["source"]
    return ["helm", "template", app["metadata"]["name"], src["chart"], "--repo", src["repoURL"], "--version", str(src["targetRevision"]),
            "--namespace", app["spec"]["destination"]["namespace"], "-f", "-"]


def main(root):
    with open(f"{root}/{INSTALL}", encoding="utf-8") as f:
        platform = redis_images(yaml.safe_load_all(f))
    with open(f"{root}/{APPS}", encoding="utf-8") as f:
        app = next(d for d in yaml.safe_load_all(f) if d and d.get("kind") == "Application")
    values = yaml.safe_dump(app["spec"]["source"].get("helm", {}).get("valuesObject", {}))
    out = subprocess.run(chart_command(app), input=values, stdout=subprocess.PIPE, text=True, check=True).stdout
    chart = redis_images(yaml.safe_load_all(out))
    for name, images in ((INSTALL, platform), (APPS, chart)):
        if not images:
            sys.exit(f"redis_images: no Redis image found in {name}")
    print("\n".join(sorted(platform | chart)))


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
