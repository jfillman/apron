# The fresh-cluster sync test (AW-5)

`.github/workflows/fresh-cluster.yaml` runs `tests/fresh-cluster/run.sh` on a GitHub-hosted runner. It creates an empty kind
cluster and installs the dev profile from scratch, following the same steps [after-up.md](after-up.md) gives a person.
The test passes only when every Argo CD Application is Synced and Healthy. Namespace-order and CRD-order mistakes only show
on a cluster that has never seen the render. Bug 2 of the AWS install was one: `glidepath-control-plane` never synced
because nothing created `fulcio-system`, and no offline render test could catch it.

**Never run it on a laptop.** It installs the dev profile, less the observability stack (next section).

## What it leaves out, and why (I-8, M-57)

The test's `cluster.yaml` sets `components.observability=false`, the profile's own switch. These 13 apps are not created
and not judged: `kube-prometheus-stack`, `grafana-admin`, `argocd-sync-alerts`, `argo-rollouts-metrics`, `loki`, `tempo`, `thanos`, `thanos-receive-access`, `minio`,
`minio-secrets`, `otel-collector`, `otel-instrumentation` and `opentelemetry-operator`. The list is `LEFT_OUT` in
`tests/fresh-cluster/apps.py`. Step 1 renders the full dev profile as well, prints each left-out app, and fails the test
unless the switch drops exactly that list, so the omission is explicit and cannot grow quietly. Every other app is judged
as before; `excusable()` and the pass/fail rules did not change. `FRESH_OBSERVABILITY=true` keeps the stack.

Two things the apps that remain need from the stack are still installed, by step 2b of `run.sh`, with no pod: the Prometheus
Operator CRDs (from the `kube-prometheus-stack` chart version the render pins), because `sloth`, `autopilot-gateway`,
`tekton-operator` and `glidepath-control-plane` write ServiceMonitor, PodMonitor and PrometheusRule objects, and the
`observability` namespace, which `backstage-ingestor-rbac`'s Role lives in. Without them (runs 48973612105, 48973631388 and
48973650022 on apron#379, which had only the switch) those apps never synced.

Why: the dev profile asks for about 11 CPUs and the runner has 4. On runs 48961861286, 48961869457, 48961877055 and
48879259397 the kind node went NotReady (`NodeNotReady` events), Deployments stalled at Progressing and `kubectl` became
unreachable. The observability stack is the heaviest part (Prometheus, Loki, Tempo, Thanos, MinIO, the collector), and a sync
order bug in it would not show on this test.

What covers it instead: the offline render tests, which render the dev profile with the stack on and check the output
(`bash tests/run.sh`). `tests/cases/01-lab.sh` renders the dev cluster and no token is left; `61-sync-policy.sh` checks the
rendered sync policy of every Application, including the 13 above, against `tests/fixtures/sync-inventory.yaml`;
`69-sync-failed-alert.sh` checks the sync-failed alert rule and the kube-prometheus-stack settings it needs; `20-gate-i44.sh`
checks that the gate's alerts refuse a cluster without the stack; and `64-fresh-cluster.sh` checks the switch drops exactly
`LEFT_OUT`. None of them syncs the stack on a cluster: that is the gap this leaves.

The run's diagnostics step prints the numbers for the next decision if the node still goes NotReady: the peak memory and CPU
of the runner and each kind node container (`tests/fresh-cluster/sample.sh`, a sample every 20s), the node conditions, the
`NodeNotReady` event count, and the sync phase's wall time (`sync phase (steps 5 and 6)` in the log).

## When it runs

- Nightly (04:41 UTC) and by hand (`workflow_dispatch`, with an optional `timeout` in seconds).
- The workflow triggers on pull requests and pushes to main that change what renders a cluster (`versions.yaml`,
  `profiles/`, `runtimes/`, `templates/`, `apron`, `hack/render.py`, `apronlib.py`, `check.py`, `new_cluster.py`, the
  test itself), but for now the positive job skips there and runs nightly and by hand only: it is red on known
  fresh-cluster render bugs (CRD and namespace order, a Cilium policy on kind), tracked on the board, and must not gate
  pull requests until they are fixed. The negative still runs on a pull request that changes the test.

A scheduled run that does not pass opens a GitHub issue with the run's link and the failed step
(`hack/scheduled-run-issue.sh`, label `scheduled-failure: fresh-cluster`). Further failed nights comment on it, and the next
scheduled run that passes closes it. `install-checks` does the same under its own label.

## What it does

1. Renders cluster `fresh-dev` (the dev profile on the kind runtime, `--scm-owner jfillman`: the public Airframe, Glidepath and
   Clearance repos and charts). It serves the cluster repo and its tenants repo from the runner over git's smart HTTP on
   TLS (`git_http.py`, a self-signed certificate) at the kind network's gateway address. `clearance.feedReaders` names a
   remote gate agent, so the gate host routes the remote gate's calls.
   Capacity, not the render: the dev profile requests about 11 CPUs and a runner has 4. The test adds `FRESH_WORKERS`
   (default 3) worker nodes to the kind config. Each one reports the runner's CPUs, so the scheduler can place what the
   render asks for. Nothing Argo CD syncs changes.
   The registry, not the render: the runner then pulls both Argo CD instances' Redis images with retries, before a cluster
   exists. The references come from the render (`redis_images.py`). An image that cannot be pulled ends the test here, with
   its name (`pull-image.sh`). When Amazon's registry limits the runner, the same tag comes from Docker Hub, with a warning.
   After step 2 the images are loaded into the kind nodes. The test's copy of `install.yaml` uses
   `imagePullPolicy: IfNotPresent` for Redis; what Apron ships keeps `Always`.
2. Runs `apron up`, which creates the cluster, installs Calico and Argo CD, and stops at the hand-planted Secrets.
3. Plants those Secrets with throwaway values made on the runner. Each served repo gets a Repository Secret.
4. Runs `apron up` again, which applies the root app-of-apps, then `apron fleet add` writes the cluster's own record.
5. Starts one AgentRun reaper run before its CRD exists. Then syncs the manual Applications, in after-up.md's order.
6. Waits until every app passes (`apps.py wait`). An app passes when it exists, is Synced and Healthy, and its last operation
   did not fail. On a timeout it prints `FIRST FAILING APP: <name>: <sync/health>: <last sync message>`, then every failing
   app. Apps are ordered by sync wave and the after-up.md order, so the first one is the likeliest cause.
7. Calls, through the Gateway on `clearance.<domain>`, as a verifier the core accepts (`app-*-cicd/pipeline-runner`, a
   token minted per call): `POST /v1/clearances`, `GET /v1/clearances/{id}`, `GET /v1/clearances/{id}/wait`. These are
   the routes apron#311 added for a remote CMP and PreSync wait Job.
8. Checks that the reaper run from step 5 succeeded and that no reaper Job failed.

## The negative

A second job removes `50-glidepath/sigstore-namespace` (bug 2's fix) from the render. It passes only when the test fails
and names `glidepath-control-plane` with `fulcio-system` in its reason, so an unrelated failure of that app does not
pass it. It runs nightly, by hand, and on a pull request or push that changes the test itself.
Otherwise it stops at its first step.

## Ordering on a fresh cluster

The root app-of-apps waits on no child Application's health, so each Application must reach Synced and Healthy on its
own, whatever order its dependencies arrive in. The test found six places where one did not (board strips W-80 to W-85).
The rules the fixes follow:

- **A namespace another Application needs is declared, early and never pruned.** `50-glidepath/namespaces`
  (`glidepath-namespaces`, wave -1) declares `platform-system` and `platform-catalog`, as `50-glidepath/sigstore-namespace`
  declares `fulcio-system` and `tekton-operator/namespace.yaml` declares `tekton-pipelines`. Each carries
  `Prune=false,Delete=false`. `glidepath-control-plane`'s PreSync hooks need `platform-catalog` (W-84), and
  `backstage-ingestor-rbac`'s glidepath-api grants need `platform-system` (W-81).
- **An Application whose kinds come from another Application's CRDs skips the dry run for them**
  (`SkipDryRunOnMissingResource=true`), so the dry run does not refuse the whole sync. These are `autopilot-gateway` and
  `clearance-config` (CloudNativePG's `Cluster`: W-80), `clearance`, `glidepath-catalog` (Tekton's `Task` and `Pipeline`: W-83),
  `gateway-routes` and `tekton-operator`.
- **Each of those, and each one that waits on another's namespace, retries for about an hour** (15 tries, 30s doubling to
  5m). That covers the manual syncs a person makes in after-up.md's order, and the Tekton operator's install. When the
  retries run out, a person syncs the Application by hand once its dependency is there. `gateway-routes` gave up after 5
  tries before `tekton-operator` made `tekton-pipelines` (W-82). The namespace #324 added in `tekton-operator` was
  necessary for that fix, but it did not fix it alone.
- **No wave blocks on a resource whose source comes later.** PaC's ExternalSecret (`pipelines-as-code-secret`) reads
  `platform-secret-store`, which `glidepath-control-plane` makes, and `glidepath-control-plane` waits on Tekton. That
  ExternalSecret is now `tekton-operator`'s last wave (3), after the TektonConfig, so Tekton installs first.
- **A policy is one the runtime's CNI enforces.** kind runs Calico, so `runtimes/kind.yaml` sets
  `networkPolicy.ciliumEntity: false`: Clearance's API-server rule is an ipBlock, and there is no CiliumNetworkPolicy (W-85).

## CronJobs that start before their CRDs

The AgentRun reaper's CronJob (`55-autopilot/agentrun-reaper`) syncs with the root. Its CRD only arrives once Crossplane
runs the service catalog's XRD. A reaper run first reads API discovery for `catalog.hangar.io/v1alpha1`. Until `agentruns`
is served, the run exits 0 without listing anything, because no AgentRun can exist yet. Its `failedJobsHistoryLimit` is 1.
Before this change each early run 404'd, and the failed Jobs stayed in history looking like a live fault.

`argo-rollouts/notification-prune` reads the Rollout CRD from its own Application, which Argo CD applies before the
CronJob, so it needs no start condition.

The judge, the left-out list and the Redis image reader have offline unit tests: `test_apps.py` and `test_redis_images.py`, run by `tests/cases/64-fresh-cluster.sh`.
