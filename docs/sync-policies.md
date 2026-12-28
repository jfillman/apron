# Sync policies: no app left silently OutOfSync

Every Argo CD Application Apron renders either syncs automatically or says, in its own template, why a person syncs it. A manual
Application that falls behind its target raises an alert, so it is never left OutOfSync unseen (the case that prompted this:
`kube-prometheus-stack` on eks-man stayed OutOfSync after a gitops merge, 2026-11-28).

## The rule

- **Automated** (`syncPolicy.automated`, with `selfHeal`): configuration, secrets, policy, routes, the observability stack, and
  anything whose bump is a plain rollout. A gitops merge deploys it.
- **Manual**: only where syncing changes more than the app: operators whose upgrade restarts controllers, webhooks or databases,
  one-time installs, and the cluster registry. A manual Application carries the annotation `hangar.io/sync-manual-reason`, which
  says what syncing it changes.
- The inventory is `tests/fixtures/sync-inventory.yaml`: every rendered Application by name, as automated or manual.
  `tests/cases/61-sync-policy.sh` renders the lab and EKS clusters and fails when an app the inventory marks automated renders
  manual, when a manual app has no reason, or when an Application is not in the inventory (a new app is classified when it is added).

## The manual apps

| Application | Why it is manual: what syncing it changes |
| --- | --- |
| `airframe-service-catalog` | Manual off the control-plane cluster: a pin bump replaces XRDs and Compositions that live XRs already use, so it is synced on the control plane first (automated there) and then by a person here. |
| `argo-rollouts` | Operator install. A version bump restarts the Rollouts controller and its CRDs, and every in-flight canary pauses its analysis; sync it when no release is mid-rollout. |
| `cert-manager` | Operator install every certificate depends on. A bump restarts the webhook and controllers; a bad bump stops issuance cluster-wide, so a person syncs it and watches. |
| `cloudnative-pg` | Operator install. An operator upgrade rolls the instance manager inside every PostgreSQL cluster pod it runs (a restart of each database), so a person picks the moment. |
| `cluster-registry` | A registry change is attested by a person: syncing it rewrites the cluster-gate ConfigMaps every Composition reads, so a wrong record changes where releases may go. |
| `crossplane` | Control-plane install. A bump restarts Crossplane and its package manager, and the chart's generated webhook certificates are ignored on purpose (see ignoreDifferences); a person syncs and watches the providers. |
| `external-secrets` | Operator install every ExternalSecret depends on. A bump restarts the controller and webhook; a bad bump stops every secret refresh, so a person syncs it and watches. |
| `infisical` | One-time install with a hand-made bootstrap Secret and a bootstrap Job that must run once; syncing it again re-runs the Job (see the notes above). |
| `minio` | Stateful object store: the bucket for Thanos blocks and the break-glass evidence buckets. A chart change can restart it and its volume attaches to one zone, so a person syncs it. |
| `mongodb-kubernetes` | Operator install. An operator upgrade can roll every MongoDB deployment it manages, so a person picks the moment. |
| `rabbitmq-operators` | Operator install. An operator upgrade can roll every RabbitMQ cluster it manages, so a person picks the moment. |

Made automated by AW-11 (they were manual): `argocd-platform-repo-creds`, `minio-secrets`, `holmesgpt-creds`, `holmesgpt`,
`kube-prometheus-stack`, `loki`, `tempo`, `thanos`, `otel-collector` and `sloth`. `airframe-service-catalog` was already automated on
the control-plane cluster (`isControlPlane`) and stays manual elsewhere. To move an app from one list to the other, change its
template, its line in the inventory and this table together.

## Applications that need another Application's CRDs (OPS-4)

On a fresh cluster Argo CD syncs every Application at once, so one can start before the CRDs it renders are served, and its default
retry (5 tries) runs out ("failed to discover server resources for group version ... retried 5 times"). `sloth` (kube-prometheus-stack's
PodMonitor and PrometheusRule), `opentelemetry-operator` (cert-manager's CRDs), `mongodb-kubernetes` and `analysis-catalog` (argo-rollouts'
ClusterAnalysisTemplate) and `grafana-admin` (external-secrets' ExternalSecret and Password) carry the same policy as `gateway`, `gateway-routes` and `trust-manager`: `SkipDryRunOnMissingResource=true`, and
`retry` with limit 15, backoff 30s doubling to 5m (about an hour). The retry is the fix for any cluster, whatever the order the providers come up in;
sync waves do not order separate Applications here, and a wave cannot wait for a manual provider. `tests/cases/72-crd-consumers-retry.sh` holds it.

## The alert

`40-observability/argocd-sync-alerts/` renders, on every cluster with `components.observability`, a ServiceMonitor for each Argo CD instance's
application controller (platform: `argocd-metrics` in `argocd`, port 8082; app-owner instance, where the Clearance-gated apps live:
`argocd-apps-application-controller-metrics` in `argocd-apps`, enabled by `controller.metrics` in `argocd-apps-install`) and a PrometheusRule `argocd-manual-sync`:

- `ArgoCDManualAppOutOfSync` (severity `warning`): `argocd_app_info{autosync_enabled="false", sync_status="OutOfSync"}` for more than
  one hour. It names the app, its project, source repo and namespace. `argocd_app_info` has no revision label, so the description
  gives the command that shows the commit the app is behind on (`argocd app diff <app>`; the Application's `status.sync.revision`).
- `ArgoCDAutomatedAppOutOfSync` (warning): the same for an automated app (`autosync_enabled="true"`) that stays OutOfSync for more than two hours, which means it is stuck: a failed sync is not retried for the same commit, or a manifest was removed from git while `prune` is off. Pruning stays the owner's decision.
- `ArgoCDSyncFailed` (warning, `rule-sync-failed.yaml`, PrometheusRule `argocd-sync-failed`): an Application whose last sync operation ended `Failed` or `Error` more than one hour ago and was not replaced by a newer one. Its labels carry `name`, `exported_namespace`, `phase`, `revision` (the revision the sync tried) and `target_revision` (the Application's `targetRevision`). It reads kube-state-metrics' custom resource state for Applications (`argocd_application_operation_finished_timestamp_seconds`, configured in the `kube-prometheus-stack` Application's values). See "A held change" below.
- `ArgoCDAppMetricsMissing` and `ArgoCDAppsMetricsMissing`: no `argocd_app_info` from the platform instance (`namespace="argocd"`) or from `argocd-apps` for 15 minutes, because the rules above are silent without the metric. The out-of-sync alerts group by the scrape namespace, so two instances never merge an Application of the same name.

Routing is what every Hangar PrometheusRule uses: the label `release: kube-prometheus-stack` (the stack's rule selector) in
`observability`, severity `warning`. The rule reaches the stack's Alertmanager; Apron renders no Alertmanager receiver or route
config, so delivery to the owner's channel is the Alertmanager configuration of each cluster (outside this repo).

## After a gitops merge

This is the step added to the rollout chain (hangar spec, "The release chain", after the Argo sync watch):

> After a gitops merge, list the apps it made OutOfSync and sync or hand over each one:
> `kubectl --context <cluster> get applications.argoproj.io -n argocd -o jsonpath='{range .items[?(@.status.sync.status=="OutOfSync")]}{.metadata.name}{"\t"}{.spec.syncPolicy.automated}{"\n"}{end}'`.
> An empty second column is a manual app: sync it (or hand it to the owner with the reason from its
> `hangar.io/sync-manual-reason` annotation). An automated app that stays OutOfSync for two hours raises `ArgoCDAutomatedAppOutOfSync`: read its conditions.
> If nobody does this within the hour, `ArgoCDManualAppOutOfSync` fires.

## A held change (an expired release approval)

On a gated Application the Clearance gate's PreSync wait Job holds the sync until the release is approved. If nobody approves
in time, the Job ends with `still holding after 24h; nothing was applied`. That is by design: an expired approval applies
nothing. The Application keeps a `SyncError` on that commit and Argo CD does not retry it, so the change sits there until a
person acts. After one hour `ArgoCDSyncFailed` fires, naming the Application and its revisions.

See the held change:

- `kubectl --context <cluster> -n <namespace> get application <app> -o jsonpath='{.status.operationState.phase}{"\t"}{.status.operationState.message}{"\n"}'`:
  `Failed` and the wait Job's message.
- `argocd app get <app>`: the conditions and the last operation; `argocd app diff <app>` shows what the held revision would change.
- The revision it tried is `status.operationState.syncResult.revision` (the alert's `revision` label).
- The wait Job (label `clearance.hangar.io/injected=wait`, or `clearancehq.dev/injected=wait` at the product domain's migration step 3; namespace of the Application's destination) and its log say what it was waiting for.

Retry: approve the change again in Clearance (the same release, or a new one if the old request is closed), then sync the
Application (`argocd app sync <app>`, or the Argo CD UI). The new operation replaces the failed one and the alert resolves.
Do not clear the error by editing or deleting the Job or the Application's operation: that skips the approval the gate holds.
