# The fresh-cluster sync test (AW-5)

`.github/workflows/fresh-cluster.yaml` runs `tests/fresh-cluster/run.sh` on a GitHub-hosted runner. It creates an empty kind
cluster and installs the dev profile from scratch, following the same steps [after-up.md](after-up.md) gives a person.
The test passes only when every Argo CD Application is Synced and Healthy. Namespace-order and CRD-order mistakes only show
on a cluster that has never seen the render. Bug 2 of the AWS install was one: `glidepath-control-plane` never synced
because nothing created `fulcio-system`, and no offline render test could catch it.

**Never run it on a laptop.** It installs the whole dev profile.

## When it runs

- Nightly (04:41 UTC) and by hand (`workflow_dispatch`, with an optional `timeout` in seconds).
- The workflow triggers on pull requests and pushes to main that change what renders a cluster (`versions.yaml`,
  `profiles/`, `runtimes/`, `templates/`, `apron`, `hack/render.py`, `apronlib.py`, `check.py`, `new_cluster.py`, the
  test itself), but for now the positive job skips there and runs nightly and by hand only: it is red on known
  fresh-cluster render bugs (CRD and namespace order, a Cilium policy on kind), tracked on the board, and must not gate
  pull requests until they are fixed. The negative still runs on a pull request that changes the test.

## What it does

1. Renders cluster `fresh-dev` (the dev profile on the kind runtime, `--scm-owner jfillman`: the public Airframe, Glidepath and
   Clearance repos and charts). It serves the cluster repo and its tenants repo from the runner over git's smart HTTP on
   TLS (`git_http.py`, a self-signed certificate) at the kind network's gateway address. `clearance.feedReaders` names a
   remote gate agent, so the gate host routes the remote gate's calls.
   Capacity, not the render: the dev profile requests about 11 CPUs and a runner has 4. The test adds `FRESH_WORKERS`
   (default 3) worker nodes to the kind config. Each one reports the runner's CPUs, so the scheduler can place what the
   render asks for. Nothing Argo CD syncs changes.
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

## CronJobs that start before their CRDs

The AgentRun reaper's CronJob (`55-autopilot/agentrun-reaper`) syncs with the root. Its CRD only arrives once Crossplane
runs the service catalog's XRD. A reaper run first reads API discovery for `catalog.hangar.io/v1alpha1`. Until `agentruns`
is served, the run exits 0 without listing anything, because no AgentRun can exist yet. Its `failedJobsHistoryLimit` is 1.
Before this change each early run 404'd, and the failed Jobs stayed in history looking like a live fault.

`argo-rollouts/notification-prune` reads the Rollout CRD from its own Application, which Argo CD applies before the
CronJob, so it needs no start condition.

The judge has offline unit tests: `tests/fresh-cluster/test_apps.py`, run by `tests/cases/64-fresh-cluster.sh`.
