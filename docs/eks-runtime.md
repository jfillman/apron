# The EKS runtime file owns every EKS difference (AW-1)

Everything that differs on EKS comes from `runtimes/eks.yaml`, never from a cluster's own `cluster.yaml` and never
from a template default. A lab (`kind`, `kiac`) and `existing` state the same keys with their own values, so a lab
default cannot leak onto EKS (and an EKS value cannot leak onto a lab). `tests/cases/63-runtime-owned.sh` renders one
cluster per runtime and asserts each value.

## Runtime-owned keys

| Key | eks | kind, kiac, existing | What reads it |
|---|---|---|---|
| `ci.coschedule` | `pipelineruns` | `disabled` | Tekton `pipeline.coschedule` (`@@CI_COSCHEDULE@@`, tekton-operator/tektonconfig.yaml). EBS volumes are ReadWriteOnce: one PipelineRun's pods must share one node. |
| `ci.pinZone` | `true` | `false` | Pins Tekton's affinity assistant to one zone (below). |
| `ci.workspaceFsGroup` | `65532` | `65532` | The fsGroup the `tekton-workspace-fsgroup` MutatingPolicy sets on Tekton TaskRun pods (`@@CI_FSGROUP@@`). A fresh EBS volume's root is `root:root 0755`, so steps (uid 65532) could not write it. It is a Pod mutation, never Tekton's default pod template (`cicd-run-shape` refuses that). The labs state the same value only because the policy has always rendered there. |
| `networkPolicy.ciliumEntity` | `false` | `true` (kind: `false`) | Whether a chart's NetworkPolicy matches the API server as Cilium's `kube-apiserver` entity (`@@NETPOL_CILIUM_ENTITY@@`, Clearance's `kubeAPIServer.ciliumEntity`). The VPC CNI has no `cilium.io` CRDs and matches the API server by ipBlock. kind runs Calico (`runtime.cni`), which enforces the ipBlock rule and has no `cilium.io` CRDs either (W-85: the CiliumNetworkPolicy failed the fresh-cluster test's Clearance sync). |

Owned only by a runtime whose file states them (a lab sets `tower.issuerType` by hand; eks fixes it):

| Key | eks | What reads it |
|---|---|---|
| `traefik.loadBalancer.targetType` | `ip` | The NLB's `nlb-target-type` annotation (`@@TRAEFIK_LB_TARGET_TYPE@@`). |
| `traefik.loadBalancer.alpnPolicy` | `HTTP2Preferred` | The NLB's `alpn-policy` annotation (`@@TRAEFIK_LB_ALPN_POLICY@@`): without it a browser holds 6 HTTP/1.1 connections and Tower's live views starve the rest. |
| `tower.issuerType` | `eks` | `apronlib.jwks_url` (AW-3): an EKS issuer serves its keys at `<issuer>/keys`. |

`apron check` (and `apron render`) refuse a `cluster.yaml` that sets one of these, naming the key, even when the value
equals the runtime's own:

```
error: networkPolicy.ciliumEntity is owned by runtimes/eks.yaml: remove it from cluster.yaml (it differs by runtime, not by cluster; docs/eks-runtime.md)
```

One related value is the cluster's own fact and may be set: `ci.zoneSuffix` (default `b` on eks, the zone letter of the
nodes that run CI; the zone is `<runtime.eks.region><zoneSuffix>`, for example `us-east-1b`).

Already runtime values before AW-1 (set in `runtimes/eks.yaml` under `traefik.loadBalancer`): the NLB class, scheme and the
`ssl-ports` annotation. The ACM certificate and the source ranges are each cluster's own (a different account's certificate,
a different allow-list: `cluster.yaml`, from Terraform's `apron_values`). Storage class, volume binding mode and zone spread
are Terraform's (hangar-infra: the `gp3` StorageClass, `WaitForFirstConsumer`); Apron renders no StorageClass or spread
rule, so there is no Apron value to move.

**Other runtimes with an NLB.** `traefik.loadBalancer.targetType` and `alpnPolicy` are owned only where a runtime file
states them (eks). On a runtime that does not, a `cluster.yaml` that sets `traefik.loadBalancer.certificateArn` must now
also set both, and `apron check` refuses it otherwise, naming the missing key. Before upgrading such a cluster, add them,
for example `targetType: ip` and `alpnPolicy: HTTP2Preferred`; a cluster without `certificateArn` needs neither.

## One build, one zone (I-92)

EBS volumes bind to the zone of their first consumer (`gp3` is `WaitForFirstConsumer`) and cannot move. A build uses two
kinds of volume:

- the run's `source` workspace, a `volumeClaimTemplate` PVC that Tekton's affinity assistant (`coschedule: pipelineruns`)
  schedules first, and
- the per-app `build-cache-<app>` PVC, long-lived, which Glidepath's `build-source` and `run-tests` Tasks mount as a
  plain `volumes:` entry (glidepath `charts/glidepath-catalog/templates/tasks/build-source.yaml`). It is not a workspace,
  so the affinity assistant does not see it.

On eks-dev (2026-11-29) a run's `source` PVC bound in `us-east-1a` while `build-cache-backstage` sat in `us-east-1b`.
`build-source` and `unit-test` need both, so no node fit ("didn't match PersistentVolume's node affinity") and the
PipelineRun ran to its one-hour timeout.

With `ci.pinZone` the affinity assistant's pod template (`default-affinity-assistant-pod-template`) carries
`nodeSelector: topology.kubernetes.io/zone: <zone>`. Every run's `source` PVC then binds in that zone, and the cache's
first consumer (a TaskRun pod, which follows the assistant) does too. The cost: CI uses one zone's nodes only, so keep
nodes for CI there. If the cluster's CI nodes are in another zone, set `ci.zoneSuffix` in `cluster.yaml`.

Existing caches: a `build-cache-*` PVC created before this change may sit in another zone. It is a cache, so deleting the
PVC resets it (the chart recreates it empty, and its first consumer binds it in the pinned zone). That is an owner step
on each cluster; Apron does not delete it.
