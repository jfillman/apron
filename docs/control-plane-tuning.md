# Control-plane tuning

A single-node kiac or kind cluster runs etcd, the API server, the controller manager and the scheduler on one node.
When etcd or the API server is slow, `kube-controller-manager` and `kube-scheduler` can lose their leader-election
lease and exit. The kubelet restarts them, each restart re-lists everything from the API server, and that makes it slower still.

Seen on hangar-dev (2026-11): 362 controller-manager and 348 scheduler restarts, with `leaderelection lost` and
`Failed to renew lease ... context deadline exceeded` (the lease GET timed out at 5 s). etcd logged ~1,800 `apply request took too long`
per 10 minutes and `slow fdatasync` of 1.7 s; the API server used ~2.3 cores and 7 GiB over 474 CRDs and 517 Crossplane MRDs.
Small calls still answered in 0.1 s, a full CRD LIST timed out at 60 s.

## What it changes

Both components, and only these:

| Flag | Default | Here |
|---|---|---|
| `--leader-elect-lease-duration` | 15s | 60s |
| `--leader-elect-renew-deadline` | 10s | 40s |
| `--leader-elect-retry-period` | 2s | 10s |

A renewal attempt now has 40 s overall to succeed instead of 10 s, and
a dead leader's lease expires after 60 s instead of 15 s. On a single node there is no second instance to take over, so
the longer lease costs nothing: the only effect of a slow renewal is that it no longer kills the process.
The rule is lease > renew > 1.2 x retry; the script refuses values that break it.

Not changed, on purpose: `--kube-api-qps`/`--kube-api-burst` (defaults 20/30 are already low; lowering them would slow the
garbage collector and namespace controller, whose discovery over ~1,000 resource types is the heavy part, while the fix
for the re-list storm is to stop the restarts) and the `--concurrent-*-syncs` flags (the cost is the lists, not the workers).
The API server and etcd are not touched either, unless you ask for the CPU requests below (`--cpu-requests`); see also "Next, not done here".

## Running cluster

`hack/control-plane-tuning.sh` (python3 with PyYAML, kubectl, jq on the workstation; the node needs only `cat`, `cp`, `mv`,
`mkdir`, `chmod`, `tee`, `ls`). `--cluster` is the kubectl context. `--node-exec` defaults to
`container exec -i <node>` (kiac); for kind use `--node-exec "docker exec -i <node>"` or `"ssh HOST podman exec -i <node>"`.

```
hack/control-plane-tuning.sh plan     --cluster hangar-dev        # read-only: the exact diff, nothing written (the default command)
hack/control-plane-tuning.sh apply    --cluster hangar-dev --yes  # one component at a time
hack/control-plane-tuning.sh verify   --cluster hangar-dev
hack/control-plane-tuning.sh rollback --cluster hangar-dev --yes
```

Values come from `--lease-duration/--renew-deadline/--retry-period`, or from the cluster's `runtime.controlPlane.leaderElection`
with `--cluster-dir DIR` (defaults 60s/40s/10s on kiac and kind).

**When to use it.** `kubectl -n kube-system get pods` shows kube-controller-manager or kube-scheduler with many restarts, and
their logs (`kubectl -n kube-system logs --previous ...`) say `leaderelection lost`. Do not use it to hide a node that is
out of memory or CPU: check `container ls` first (kiac sizes the control plane with `--cp-memory`, not `--memory`).

**Safety.** Before anything is written:

- the context must exist and have exactly one control-plane node, and that node's own `/etc/hostname`, read through
  `--node-exec`, must equal the node's name (a `--node-exec` aimed at another cluster is refused);
- a flag already set to a different value is refused for both components before either is touched; the same values are a no-op;
- the edit inserts three lines after the last argument of the command list and nothing else, and the result is parsed to
  confirm it differs from the original by exactly those arguments.

`apply` takes the scheduler first, then the controller manager, and for each: backs the manifest up to
`/etc/kubernetes/hangar-backup/kube-<component>.yaml.<UTC stamp>` (outside `manifests/`, where the kubelet would run it), stages
the new file beside it and `mv`s it into place (atomic, mode 0600), then waits for the static pod to restart Ready with the
new flags, waits for the new lease (`spec.leaseDurationSeconds` equals the new value, held by this node), and holds for
`HOLD_MINUTES` (5): no restart, no lost lease, renewTime fresh. Any failure restores that component's backup
by itself and exits non-zero. Without `--cpu-requests` it never touches `kube-apiserver.yaml` or `etcd.yaml`.
Timeouts: `WAIT_SECONDS` 300, `ACQUIRE_SECONDS` 240, `POLL_SECONDS` 15.

**Verify.** `verify` checks the flags in both manifests, the pods Ready, and each lease's duration, holder and age, and prints the
restart counts. `restartCount` only grows, so judge the fix by reading it again hours later: it should not have moved.

**Rollback.** `rollback` (without `--yes` it prints the diff only) restores the newest `kube-<component>.yaml.<stamp>` backup per
component (`--backup STAMP` picks one, `--component` one component) after saving the current file as
`.pre-rollback-<stamp>`. By hand, from the node: `cp /etc/kubernetes/hangar-backup/kube-scheduler.yaml.<stamp>
/etc/kubernetes/manifests/kube-scheduler.yaml`. Never leave a copy in `manifests/`: the kubelet would run it as a second pod.

The node's filesystem survives node restarts. A recreated cluster does not keep the edit.

## CPU requests for the control plane (`--cpu-requests`)

**Why.** On a single node the kernel shares CPU between cgroups by weight, and the weight follows the pod's CPU request. kubeadm
gives the static pods small requests (kube-apiserver 250m, etcd 100m, kube-controller-manager 200m, kube-scheduler 100m: 650m
in all). hangar-dev has 11 allocatable CPUs; its pods request about 9.2 and use about 1.2 when quiet. In a CPU spiral the
API server got under 3% of the node while needing about 2.5 cores, timed out, and the controllers lost their leases and
restarted. A larger request gives the control plane priority when the node is contended, and costs nothing when it is idle (a
request is a weight and a scheduling reservation, not a cap). No CPU limit is added.

| Component | kubeadm default | `--cpu-requests` default | Flag |
|---|---|---|---|
| kube-apiserver | 250m | 1000m | `--apiserver-cpu` |
| etcd | 100m | 500m | `--etcd-cpu` |
| kube-controller-manager | 200m | 200m | `--controller-manager-cpu` |
| kube-scheduler | 100m | 100m | `--scheduler-cpu` |

Values are `N` or `Nm`. Only `resources.requests.cpu` of the one container changes; memory requests and limits stay.

```
hack/control-plane-tuning.sh plan     --cluster <context> --cpu-requests              # read-only
hack/control-plane-tuning.sh apply    --cluster <context> --cpu-requests --yes
hack/control-plane-tuning.sh verify   --cluster <context> --cpu-requests
hack/control-plane-tuning.sh rollback --cluster <context> --cpu-requests --yes        # etcd and the API server
```

**What apply does.** With `--cpu-requests`, `plan`, `apply`, `verify` and `rollback` also cover `etcd.yaml` and
`kube-apiserver.yaml` (the only case in which the script touches them). `apply` goes scheduler, controller manager, etcd, then
the API server last; the scheduler and the controller manager also get the lease flags above in the same edit if they lack them,
so each restarts once. Each component uses the same machinery as above: backup to `/etc/kubernetes/hangar-backup`, new file
beside it, atomic `mv`, wait for the pod Ready with the new value, hold for `HOLD_MINUTES`, and on failure restore that
component's backup. For etcd and the API server there is no lease: readiness is the pod Ready with the new request plus
`kubectl get --raw /readyz` returning `ok`, and the API server may be unreachable for up to `WAIT_SECONDS` while it restarts.

**Read this before applying.** Applying restarts etcd and the API server. On a single node that is a short outage of the whole
cluster API (kubectl, every controller and operator, Argo CD) while each comes back: expect it to last from some seconds to a few
minutes. Workloads that are already running keep running. Choose a quiet moment. As a guard, before each etcd or API server
restart `apply` reads the node's 1-minute load average (`/proc/loadavg`) and CPU count (`nproc`) through `--node-exec` and
refuses when the load exceeds the CPU count, or when it cannot read either, so as not to restart them on a node that is
already struggling. Wait for the load to fall and run it again; nothing has been changed when it refuses. `rollback` does not
use the guard (it is the way back).

**Idempotent and cautious.** A request already at the wanted value is left alone (a second run says "already set everywhere" and
makes no backup). A request that differs is refused unless it is kubeadm's default for that component, in which case it is replaced;
roll back or edit by hand to override a value somebody chose. The refusal happens for every component before anything is changed.

**Rollback.** `rollback --cpu-requests` (without `--yes`: the diff only) puts back the newest `etcd.yaml.<stamp>` and
`kube-apiserver.yaml.<stamp>` backups; `--component etcd|apiserver|scheduler|controller-manager` and `--backup STAMP` narrow it.
By default it leaves the scheduler and the controller manager alone, because their CPU requests already match kubeadm's, so
their backup holds the lease edit, not a CPU change. Rolling back restarts etcd or the API server again.

**New clusters.**

- **kind:** `templates/hack/kubeadm-patches/etcd+strategic.yaml` and `kube-apiserver1+strategic.yaml` (rendered into the
  cluster's `hack/kubeadm-patches/`, which `hack/kind-config.yaml` mounts into the node at `/kind/kubeadm-patches` and kubeadm reads as
  static-pod patches) give a new cluster etcd 500m and the API server 1000m. The controller manager and scheduler need none (their
  kubeadm defaults are the same values). `hack/control-plane-tuning.sh render --cpu-requests` prints all four patches for other values.
- **kiac:** no kubeadm hook, so run `hack/control-plane-tuning.sh apply --cluster <context> --cpu-requests --yes` after `apron up`.
- **A recreated cluster needs it again:** the edit lives in the node's `/etc/kubernetes/manifests`, which a deleted and recreated
  cluster does not keep (a node restart does).

## New clusters

- **kind:** `hack/kind-config.yaml` carries a kubeadm `ClusterConfiguration` patch with `controllerManager.extraArgs` and
  `scheduler.extraArgs`, rendered from `runtime.controlPlane.leaderElection` (`leaseDuration`, `renewDeadline`,
  `retryPeriod`). `hack/control-plane-tuning.sh render` prints the same patch.
- **kiac:** kiac has no kubeadm hook (no create-time kubeadm patches), so a new kiac cluster gets the same edit after
  `apron up` by running `hack/control-plane-tuning.sh apply --cluster <name> --cluster-dir <dir> --yes`. `apron up` does not run it.
- **existing / eks:** managed control planes; the defaults are not rendered and the script is not for them.

## Old images on the node's disk (kind)

kind creates its nodes with `imageGCHighThresholdPercent: 100`: the kubelet removes no unused image until the disk is full. etcd
writes to the same disk, so a full disk stops the cluster. Each release of an app leaves its previous image behind, and those add up.

`hack/kind-config.yaml` sets the kubelet's own defaults instead, 85 and 80: when the node's disk is 85 % full, the kubelet removes
unused images, the longest unused first, until it is at 80 %. Images of running containers stay. A removed image is downloaded
again when a pod needs it; one that was imported by hand and is in no registry has to be imported again.

- The percentage is of the whole disk, not of the cluster's share. If other data keeps the disk above 85 %, the kubelet keeps
  removing unused images. That costs downloads but stops nothing: kind's eviction limits stay at 0 %, so no pod is evicted.
- The setting applies when a cluster is created. A running kind cluster keeps 100 % until its kubelet's configuration is changed.
- **kiac** uses the kubelet's defaults already.

## Next, not done here

Evidence-based suggestions for the API server and etcd, each needing its own review and apply (not part of this change):

- **etcd defrag and the fsync cost.** The DB is 215 MB (normal), so the slowness is `slow fdatasync` (1.7 s), i.e. the VM's
  disk, not size. A defrag (`etcdctl defrag`, one member, brief write stall) reclaims free pages and shortens the file but does
  not fix fsync latency; the real lever is faster storage for the node's `/var/lib/etcd` (host SSD-backed volume) or
  `--cpus`/`--cp-memory` headroom for the VM.
- **etcd `--heartbeat-interval` / `--election-timeout`.** A single member never holds an election, so these only matter for
  its own leader lease; raising them (e.g. 500 ms / 5000 ms) is harmless on one member but does not reduce write latency. Low value.
- **etcd `--quota-backend-bytes`.** Default 2 GiB; at 215 MB there is no pressure. Leave unless the DB grows past ~1 GiB.
- **kube-apiserver `--min-request-timeout`** (default 1800 s) governs watches only, not LISTs; it does not address the 60 s CRD LIST
  timeout. The levers for that are `--max-requests-inflight` / `--max-mutating-requests-inflight` (flow control already
  shapes load), `--default-watch-cache-size` and `--watch-cache-sizes` for the CRD-heavy resources, and fewer clients listing
  CRDs at once (Crossplane providers' MRD discovery, Argo CD resource caches).
- **Fewer restarts upstream of the API server.** The apiserver liveness probe is already relaxed (30 s x 12, see
  `templates/hack/kubeadm-patches/`); measure it again after this change before touching more.

## Timers: CronJobs, Kyverno's TTL cleanup, Argo CD refreshes (2026-11-15)

hangar-dev fell over under load that came in waves on :00/:30. What changed, by cause:

- **CronJobs fire in their own minute.** Every platform CronJob has its own minute of the hour, none on :00 or :30, period kept:
  `agentrun-reaper` `7-59/10` (`autopilot.reaperSchedule`), `clearance-targets` `3-59/15` (`clearance.targets.schedule`), and in
  Glidepath `stalled-pipeline-detector` minute 1 of every 5, `release-record-sweeper` 2 of every 10, `pr-namespace-ttl-sweep` 8 and 38,
  `pipelinerun-pruner` 13, and each app's `pr-token-refresher` at a minute derived from the app name (`cronSchedules` in Glidepath's
  control-plane values). The CronJobs set `concurrencyPolicy: Forbid` and a `startingDeadlineSeconds`.
- **Kyverno's TTL cleanup** (`cleanup.kyverno.io/ttl`; here the tower-breakglass RoleBindings and copy-mode pods) re-lists every labelled kind
  each interval. The chart default is 1m: 476 SelfSubjectAccessReviews a minute on hangar-dev. `kyverno.ttlReconciliationInterval` sets
  `features.ttlController.reconciliationInterval` (chart 3.9.2); `profiles/dev.yaml` sets 5m, other profiles keep the chart's 1m. The cost:
  a TTL object is deleted up to one interval after its TTL, so a break-glass binding can live up to 5 minutes past its TTL (the trade-off against load).
- **Argo CD refreshes.** Clearance's k8s observer stamps an annotation on `clearance-observe-heartbeat` (ConfigMap) and
  `clearance-observe-canary` (Secret) every 30 s: 360 refreshes of `clearance-observe-k8s` in 90 minutes. Argo CD's
  `resource.customizations.ignoreResourceUpdates` (platform instance) ignores that one annotation, under both of its prefixes
  (`observe-k8s.clearance.hangar.io/beat`, `observe-k8s.clearancehq.dev/beat`). `/status` of every kind was already ignored.

## Argo CD and Kyverno API load (2026-12-10)

On a one-node lab cluster the API server was starved at about 24 requests/s: Argo CD's application controller made ~118k
Application PATCHes in two days (about 1.2 cores of its own), and Kyverno's reports controller ~212k PolicyReport PUTs and ~218k GETs
and ~218k EphemeralReport LISTs. Sampled read-only: the Applications' `status.reconciledAt` was 90-400 s old (median ~180 s, the
stock re-check interval), and what changed between two samples was `status.reconciledAt` and `status.health`, so each re-check is one
PATCH. The PolicyReports that changed were Deployments' and each rewrite changed only a result timestamp (`result: skip`, a policy
that did not apply), not a finding; 294 of 723 reports were for ReplicaSets, which the webhook filters skip but the background scan
(`skipResourceFilters: true`, the chart's default) still scans. Status-only churn of the *watched* resources is already ignored: both
instances carry `resource.customizations.ignoreResourceUpdates.all` with `/status` (the platform instance in `install.yaml`, the second
from the chart's defaults), plus the per-kind lists above, so no further kind was added.

Every key is optional; unset renders exactly what it did before. To go back, remove the key.

| `cluster.yaml` key | Sets | Default (unset) | Upstream |
|---|---|---|---|
| `argocd.reconciliationTimeout` | both instances' `argocd-cm` `timeout.reconciliation` | `argocd.light`'s `600s`, else Argo CD's own (120s) | [Reconcile optimisation](https://argo-cd.readthedocs.io/en/stable/operator-manual/high_availability/) and the [argocd-cm reference](https://argo-cd.readthedocs.io/en/stable/operator-manual/argocd-cm-yaml/) |
| `argocd.reconciliationJitter` | `timeout.reconciliation.jitter` | `argocd.light`'s `120s`, else Argo CD's own (60s) | same |
| `argocd.statusProcessors` | `argocd-cmd-params-cm` `controller.status.processors` | `argocd.light`'s 10, else 20 | [High availability](https://argo-cd.readthedocs.io/en/stable/operator-manual/high_availability/#argocd-application-controller) |
| `argocd.operationProcessors` | `controller.operation.processors` | `argocd.light`'s 5, else 10 | same |
| `kyverno.backgroundScanInterval` | `features.backgroundScan.backgroundScanInterval` | the chart's `1h` | [Kyverno container flags](https://kyverno.io/docs/installation/customization/#container-flags) |
| `kyverno.backgroundScanSkipResourceFilters` | `features.backgroundScan.skipResourceFilters` | the chart's `true` (`false` stops scanning the filtered kinds, such as ReplicaSets) | same |
| `kyverno.reportsResyncPeriod` | `reportsController.resyncPeriod` (only where the reports controller runs) | the chart's `15m` | same |
| `kyverno.admissionReports` | `features.admissionReports.enabled` | the chart's `true` (`false`: no EphemeralReports; reports then come from the scan alone) | same, and the [policy reports guide](https://kyverno.io/docs/policy-reports/) |

The trade-offs: a longer `reconciliationTimeout` delays the detection of drift and of a new commit the webhook did not refresh (a
Refresh in the UI, `argocd app get --refresh` or a webhook starts a check at once); with `600s` and `120s` jitter a check comes every
10-12 minutes, about a fifth of the stock rate. Fewer `statusProcessors` slow a burst of changes, not the steady state. A longer
`backgroundScanInterval` delays the report of a resource that was already admitted and then went out of policy (admission still
evaluates every create and update, and `Enforce` policies are not touched by any of these keys). `backgroundScanSkipResourceFilters:
false` stops reporting on the kinds Kyverno's `resourceFilters` list (ReplicaSet, Node, Event, ...). `admissionReports: false` removes
the report a resource gets the moment it is admitted until the next scan.

### Pipeline runs (`argocd.excludePipelineRuns`)

Tekton copies a Pipeline's annotations onto every PipelineRun and TaskRun it starts, Argo CD's tracking annotation
(`argocd.argoproj.io/tracking-id`) included. Argo CD then counts the runs as part of the Application that delivers the Pipeline
(`glidepath-catalog`) and re-checks that Application again and again while a run and its pods change. On a one-node lab cluster one
release's gate run caused 100 re-checks of it in two minutes, and the controller used 0.9 of a core instead of 0.2.

```yaml
argocd:
  excludePipelineRuns: true
```

| `cluster.yaml` key | Sets | Default (unset) |
|---|---|---|
| `argocd.excludePipelineRuns` | adds `PipelineRun` and `TaskRun` of `tekton.dev` to `resource.exclusions` in both instances' `argocd-cm`; every other entry stays | `false`: both instances render what they did before |

It applies to both instances: each has its own `argocd-cm` and its own watch on every kind in the cluster, and either can deliver a
Pipeline. Argo CD then neither watches nor syncs the two kinds
([Resource Exclusion](https://argo-cd.readthedocs.io/en/release-3.5/operator-manual/declarative-setup/#resource-exclusioninclusion)).
The pods and volume claims of a run no longer count either: Argo CD links them to an Application through the run that owns them.
Pipelines, Tasks and every other Tekton kind stay managed.

What is lost:

- Runs and their pods no longer show in Argo CD's pages, and runs no longer in an Application's `status.resources`. Use Tekton's
  own tools, `kubectl` or Tower, which read the Kubernetes API.
- An Application that delivers a PipelineRun or a TaskRun from Git no longer syncs it, and gets an `ExcludedResourceWarning`
  condition. Leave the key off on a cluster that has one. A run in a TriggerTemplate, or in a `.tekton/` directory that Pipelines
  as Code reads, is not such a case: Argo CD does not apply those.

Why not `resource.customizations.ignoreResourceUpdates`: it is on already, with `/status` ignored for every kind, and it covers only
updates. The creation and the deletion of a run, a change of an object's health, and the changes of dependent objects without the
annotation still cause a re-check
([Reconcile Optimization](https://argo-cd.readthedocs.io/en/release-3.5/operator-manual/reconcile/)).

To turn it on, set the key, `apron render` and merge the cluster repo's pull request. The `argocd-apps` instance follows by itself.
Nothing syncs the platform instance's `01-argocd-platform/install.yaml`, so apply it with the `kubectl apply --server-side` command
that `apron render` prints. The controllers read the new list without a restart; if runs still show, restart them, as Argo CD's
documentation advises for objects already in the cache:
`kubectl -n argocd rollout restart sts/argocd-application-controller` and
`kubectl -n argocd-apps rollout restart sts/argocd-apps-application-controller`.

To undo it, remove the key (or set `false`), render, merge, and apply `install.yaml` again. Argo CD lists the runs again and the
re-checks come back; no run is changed or deleted either way.

### GitHub webhook (`argocd.webhook`)

A GitHub push webhook makes both Argo CD instances refresh an Application, or an ApplicationSet's Git and pull-request generators,
the moment its repository changes, instead of at the next re-check. Polling stays on as the fallback: `reconciliationTimeout`
(above) still applies, so a lost delivery costs one re-check interval, not a missed change. Off by default; off renders nothing new.

```yaml
argocd:
  webhook:
    enabled: true
    host: argocd-webhook.example.com   # the host GitHub posts to, on this cluster's Gateway
    secretRef:
      key: argocd-github-webhook-secret   # the Infisical secret holding the webhook's shared secret
```

| `cluster.yaml` key | Sets | Default (unset) |
|---|---|---|
| `argocd.webhook.enabled` | renders the two ExternalSecrets and the two HTTPRoutes below | `false` |
| `argocd.webhook.host` | the `hostnames` of both webhook HTTPRoutes | none: required when enabled |
| `argocd.webhook.secretRef.key` | the Infisical secret both ExternalSecrets read into `webhook.github.secret` | none: required when enabled |

`apron check` (and the render) refuses `enabled: true` with an empty `host` or `secretRef.key`, a `host` that is not a bare host
name, and a cluster without `components.gatewayRoutes`.

What renders when it is on:

- `webhook.github.secret` in each instance's `argocd-secret` (namespaces `argocd` and `argocd-apps`), from Infisical through an
  ExternalSecret (`01-argocd-platform/repo-creds/` and `02-argocd-apps/repo-creds/`). Both read the same Infisical key, so one
  GitHub hook secret serves both instances. The ExternalSecrets use `creationPolicy: Merge`: `argocd-secret` already exists and
  holds other keys (`server.secretkey`, the admin password), which Merge leaves alone; Owner would replace the Secret.
- Two HTTPRoutes on the cluster's Gateway (`60-gateway-routes/argocd-webhook-httproute.yaml` and
  `argocd-apps-webhook-httproute.yaml`), host `argocd.webhook.host`, routing only these four paths, each matched exactly
  and for the POST method only, the one GitHub's delivery uses (anything else on the host, a longer path or another method
  included, gets the Gateway's 404):

| Path on the host | Backend | Reaches it as |
|---|---|---|
| `/api/webhook` | `argocd/argocd-server` port 80 | `/api/webhook` |
| `/applicationset/api/webhook` | `argocd/argocd-applicationset-controller` port 7000 (its webhook listener) | `/api/webhook` |
| `/argocd-apps/api/webhook` | `argocd-apps/argocd-apps-server` port 80 | `/api/webhook` |
| `/argocd-apps/applicationset/api/webhook` | `argocd-apps/argocd-apps-applicationset-controller` port 7000 | `/api/webhook` |

Set it up in this order, so no route is live before its secret:

1. Create the Infisical secret named by `secretRef.key` (a long random value) in the project the cluster's
   `platform-secret-store` reads.
2. Set the block in `cluster.yaml`, `apron render`, merge the cluster repo's pull request. Check that each `argocd-secret` has
   `webhook.github.secret` before adding a hook (with no secret, Argo CD accepts unsigned deliveries). This lists key names
   only, never values:
   `for ns in argocd argocd-apps; do kubectl -n $ns get secret argocd-secret -o json | jq -r '.data | keys[]' | grep -x webhook.github.secret || echo "$ns: missing"; done`
3. Restart both ApplicationSet controllers: their webhook listener reads the secret once, when it starts (argocd-server
   picks up a change to `argocd-secret` by itself):
   `kubectl -n argocd rollout restart deployment/argocd-applicationset-controller` and
   `kubectl -n argocd-apps rollout restart deployment/argocd-apps-applicationset-controller`.
4. In the GitHub repository (or organization) settings, add one webhook per target the repository feeds:
   Payload URL `https://argocd-webhook.example.com/api/webhook` (or one of the other three paths above; `http://` when the
   Gateway serves only http), Content type `application/json`, Secret: the same value as the Infisical secret, events: Just the
   push event (add Pull requests for a repository an ApplicationSet pull-request generator watches).

To rotate the secret: change the Infisical value and the GitHub hooks' Secret together, wait for the ExternalSecrets to
refresh (`refreshInterval: 1h`, or annotate them `force-sync=$(date +%s)`), then restart both ApplicationSet controllers as in
step 3. Deliveries that fail in between are covered by polling.

To turn it off, set `enabled: false` and render. The Applications that sync these directories do not prune, so delete the two
ExternalSecrets and the two HTTPRoutes by hand; `webhook.github.secret` stays in `argocd-secret` (deletionPolicy Retain) until it
is removed from the Secret. Remove the GitHub hooks first.
