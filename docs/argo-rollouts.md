# Argo Rollouts

The component lives in `templates/10-crds-operators/argo-rollouts/`; this page is not rendered into cluster repos.
The Argo Rollouts controller and its CRDs are vendored from the upstream release asset (a raw-manifest install, not a
Helm chart). The Argo CD Application is `application.yaml`; sync is manual (`hangar.io/sync-manual-reason`): sync it
when no release is mid-rollout.

## Version per cluster

`components.argoRollouts.version` in `cluster.yaml` picks the vendored manifest. The profiles default it to `v1.9.1`.

| Version | File | Controller image |
|---|---|---|
| `v1.9.1` (default) | `install.yaml` | `quay.io/argoproj/argo-rollouts:v1.9.1` (tag only; the legacy pin) |
| `v1.9.3` | `v1.9.3/install.yaml` | `quay.io/argoproj/argo-rollouts:v1.9.3@sha256:d7babc830430e74443c82d28b2831f91ca2c84c64d849ff66cf0d26932cd4544` (multi-arch index digest) |

A cluster that sets `components.argoRollouts: true` and no version gets v1.9.1. `apron check` refuses any other
version and refuses a vendored version (other than v1.9.1) whose controller image has no `@sha256:` digest. For
v1.9.3, the upstream asset's sha256 is `b9c9a1f6e022c15bd56e67f87f93e94ce898c63b5f759db99455e44bf377f00e`.

## Not v1.10.x or v1.11.0: they can leave a Rollout stuck

On v1.10.2 and v1.11.0 a Rollout with notifications can stop: the controller logs `requeuing rollout due to stale cache`
about 10 times a second and does nothing more for it, sometimes while the Rollout looks Healthy
([argo-rollouts#5316](https://github.com/argoproj/argo-rollouts/issues/5316), no fix as of 2026-12-25). On kind, with
Hangar's notifications, v1.11.0 did so 30 times in 12,000 scalings and pod replacements, about 1 in 400. An earlier, less
sensitive count found it in releases too, but less often (1 in 12,000, against 8 in 12,000 scalings and pod replacements),
and never in 12,000 of each with notifications off. Any write to the Rollout, such as an annotation, freed it.

v1.9.x has no such check. Before Hangar takes a version from 1.10 on, the issue needs a fix in it, and
`tests/rollouts-facts` has to pass on it. That test runs only a few releases, so it would not show a hang this rare.

The count that would show it is the `rollouts-stress` workflow, run by hand with the new version: 12,000 scalings and pod
replacements on it and on v1.11.0. It passes when no Rollout got stuck or stayed unhealthy on the new version, and v1.11.0
did get stuck. Clean means a rate below about 1 in 4,000 for the hangs it can see, not zero. It can't see a loop that starts
more than about 4 seconds after a change, on a Rollout that is Healthy by then. On 2026-12-25 it counted 0 stuck in 12,000 on
v1.9.3 and 30 in 12,000 on v1.11.0 ([run](https://github.com/jfillman/apron/actions/runs/51764191083)).

## Upgrading (a new version)

1. Download the release asset: `curl -fsSL -o up.yaml https://github.com/argoproj/argo-rollouts/releases/download/<tag>/install.yaml`
   into an empty scratch directory, and compare its sha256 with the one recorded by the upgrade survey
   before you touch it. Stop if it differs.
2. Copy it to `<tag>/install.yaml` here and re-apply the local patches below, nothing else.
3. Pin the controller image to the tag plus the multi-arch index digest (`@sha256:...`, linux/amd64 and
   linux/arm64): `curl -sI -H 'Accept: application/vnd.oci.image.index.v1+json' ...` against the registry, or
   `skopeo inspect --raw`. A tag alone can be re-pointed without a commit.
4. Add the version to `ROLLOUTS_VERSIONS` and `ROLLOUTS_FILES` in `hack/check.py`, add a `MANIFEST` directory rule
   for `<tag>/`, and record the upstream sha256 in the `application.yaml` header. Then update the selectors that
   name versions, or the new version renders wrongly: in `templates/MANIFEST`, the legacy `install.yaml` rule
   excludes every version that has its own directory (add the new one to its `!=` conditions); in
   `application.yaml`, the `recurse: true` condition (and the header conditions) must be true for every
   directory-based version. The new version's render must hold only `<tag>/install.yaml` (no top-level
   `install.yaml`) and `recurse: true`.
5. Prove it: `diff` the patched file against the upstream asset (only the local patches below may differ), and
   render a cluster on the old and on the new version (the old one must not change).
6. Roll out dev first (set the version in that cluster's `cluster.yaml`, render, PR, sync when no release is
   mid-rollout), then prod. Remove the old version once no cluster uses it.

## Before the sync that changes the version

The Application's own change (`directory.recurse: true`) and the new manifest reach the cluster by different routes: the
Application object must be updated before its sync can see `<tag>/install.yaml`.

1. Confirm the live Application has it: `kubectl -n argocd get application argo-rollouts -o
   jsonpath='{.spec.source.directory.recurse}'` must print `true`. Without it, Argo CD does not read the version
   directory, and everything in the old `install.yaml` looks removed.
2. Never sync this Application with prune. In that state a prune deletes the Rollouts CRDs, and with them every Rollout
   on the cluster.

## What 1.9.1 to 1.9.3 changes

- **Manifest:** only the controller image. The CRDs and roles are the same as in v1.9.1.
- **Controller:** a change to how its workers shut down, a dashboard fix, and Go and dependency updates.
- **Facts:** the same facts with the same bodies, also when the controller restarts in the middle of a release
  (`tests/rollouts-facts/run.py`).

## Local patches to the vendored file

Exactly two, both applied to every vendored version:

1. The notification Secret `argo-rollouts-notification-secret` is wrapped in `#@if isControlPlane` ... `#@end`, with a
   comment above it. Upstream ships it empty; where notifications are on (not the control plane), the ExternalSecret
   in `notifications-external-secret.yaml` owns it, and two owners made Argo CD and External Secrets fight over it.
2. The controller container gets `resources.requests` `cpu: 100m`, `memory: 128Mi` (upstream sets only an
   ephemeral-storage limit).

v1.9.3 additionally rewrites the controller image line to add the digest (it is the pin, not a behavior patch).

## The notifications ConfigMap is Hangar's

`argo-rollouts-notification-configmap` (triggers, templates and the relay service) lives in
`notifications-configmap.yaml`, with `notifications-external-secret.yaml` and `notifications-prune.yaml`: all three are
Hangar's and are not part of the vendored file. The upstream asset has no such ConfigMap, so a re-vendor neither
carries nor removes it. Never add it to a vendored `install.yaml`; after an upgrade check that it still works against
the new controller (a release's facts still arrive once per phase).

## Metrics

`40-observability/argo-rollouts-metrics/` renders a ServiceMonitor for the controller's `argo-rollouts-metrics` Service on a
cluster with `components.observability` and `components.argoRollouts`. `honorLabels` is on, so `namespace` on
`rollout_info` and the other per-object series is the Rollout's namespace, not `argo-rollouts`:

```promql
up{service="argo-rollouts-metrics"}
rollout_info{namespace="<namespace>", name="<rollout>"}
```
