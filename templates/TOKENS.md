# Template tokens

Every `@@TOKEN@@` in `templates/` and where its value comes from. `hack/render.py` (`tokens()`) is the
authority; `tests/run.sh` fails if a token is used in a template but missing here, or listed here but unknown to
render.py. Values resolve from `cluster.yaml` over `profiles/<profile>.yaml`, `runtimes/<runtime>.yaml` and
`versions.yaml`; "derived" values follow from the cluster's name (the one-name rule) unless set explicitly.

An unknown token, a token with no value for the cluster (except the two marked optional), or a leftover `@@` stops
the render with `file:line`.

## Identity (one name)

| Token | Value from |
|---|---|
| `@@CLUSTER_NAME@@` | `name` - also the kubectl context, the fleet record, the Infisical stem (`<app>-<name>`, `glidepath-<name>`) |
| `@@CLUSTER_DOMAIN@@` | `domain`, derived `<name>.local` - hostname stem (`argocd.<domain>`) |
| `@@ISSUER@@` | `issuer`, derived `https://<issuerBase>/oidc/<name>` (`issuerBase` default `hangarplatform.dev`) |
| `@@REPO_URL@@` | `repoURL` - this cluster's GitOps repo (required, `apron init --repo-url`) |
| `@@TENANTS_REPO_URL@@` | `tenantsRepo`, derived `<repo name>-tenants` under `scm` |
| `@@TENANTS_REPO_NAME@@` | the tenants repo's bare name (prose in an AppProject description) |
| `@@GLIDEPATH_POLICY_VALIDATION_CLUSTERS@@` | glidepath#321: the control plane's `policyValidation.clusters`, a JSON map `{<cluster>: {tenantsRepoURL}}` with one entry per other cluster in the fleet's `clusters.yaml` (beside `cluster.yaml`), each from its record's `tenantsRepo` (a name under `<scm.host>/<scm.owner>`, or an https URL; the same rule as `@@TENANTS_REPO_URL@@`). A non-control-plane record with no `tenantsRepo` fails the render. Only under `#@if fleetTenantsRepos` (control plane with Glidepath and a fleet file) |
| `@@TENANT_DELETE_GUARD_ACTIONS@@` | `tenantOnboarding.deleteGuard.validationActions`, `Audit` (default) or `Deny`: the tenant-onboarding delete guard's binding (W-46 (d); rendered only with `tenantOnboarding.deleteGuard.enabled`) |
| `@@TENANT_DELETE_GUARD_USER@@` | `system:serviceaccount:argocd-apps:<tenantOnboarding.deleteGuard.controllerServiceAccount>`, default `argocd-applicationset-controller` (argocd-apps-install's ApplicationSet controller): the one requester the delete guard matches |
| `@@TENANT_SYNC_PAUSED_REGEX@@` | `tenantOnboarding.syncPaused` as one regex over `<appName>/<env>`, e.g. `^(gate-api/prod)$`: the tenant environments whose generated Application has no automated sync (the templatePatch's `$syncPaused`; rendered only with `syncPaused` set) |
| `@@TENANT_WINDOW_HELD_APPS@@` | the apps of `clearance.gate.apps` outside `clearance.gate.migration.apps`, as a YAML flow list (`["backstage", "flight-api"]`): the generator selectors that hold them in tenant-onboarding during the migration window (rendered only with the window open and at least one app held) |

## SCM and registry (no default owner)

| Token | Value from |
|---|---|
| `@@SCM_HOST@@` | `scm.host`, default `github.com` |
| `@@SCM_HOST_RE@@` | `scm.host`, regex-escaped (Kyverno image-signature subject) |
| `@@SCM_OWNER@@` | `scm.owner` - required (`--scm-owner`) |
| `@@REGISTRY_HOST@@` | `registry.host`, default `ghcr.io` |
| `@@REGISTRY_OWNER@@` | `registry.owner`, default `scm.owner` |

## Fleet (the hub is the control-plane cluster)

| Token | Value from |
|---|---|
| `@@FLEET_REPO_URL@@` | `fleet.repoURL` - the hub's repo, whose `clusters.yaml` the cluster-registry reads; on the hub, its own `repoURL` |
| `@@HUB_NAME@@` | `fleet.hub` - the control-plane cluster's name (only the reference-only `65-backstage` uses it) |
| `@@HUB_DOMAIN@@` | `fleet.hubDomain`, derived `<fleet.hub>.local` |
| `@@HUB_ADDRESS@@` | `fleet.hubAddress` - an IP for hostAliases when pods can't resolve `<hub domain>` (lab only: refused off `runtime.labNetworking`, docs/lab-networking.md; empty = no alias) |
| `@@HUB_API_SERVER@@` | `fleet.hubApiServer` - the hub's API server URL as this cluster reaches it (`observability.remoteWrite`) |
| `@@HUB_API_HOST@@` | the host part of `fleet.hubApiServer`, for the Prometheus pod's hostAliases |
| `@@HUB_CA_DATA@@` | `fleet.hubCaData` - the hub API server's CA, base64 PEM (public) |
| `@@RELAY_URL@@` | `fleet.relayUrl`, derived `http://<hubAddress or hubDomain>:30880` (Glidepath's release relay NodePort) |
| `@@INFISICAL_URL@@` | `infisical.url`, derived `http://<hub domain>:<infisical.nodePort>/api` on consumers |
| `@@INFISICAL_NODEPORT@@` | `infisical.nodePort` (versions.yaml, 31800) |

## Tower (Backstage as an Airframe app)

| Token | Value from |
|---|---|
| `@@TOWER_CLUSTER@@` | `tower.cluster` - the cluster Tower runs on (`apron init --tower-cluster` on the hub) |
| `@@TOWER_AUDIENCE@@` | `tower.audience`, default `hangar-tower`: the one audience of Tower's remote-cluster token and of the Tower cluster's Prometheus hub token, accepted by every cluster that trusts Tower (on EKS it is the identity provider config's `client_id`, set by hangar-infra) |
| `@@TOWER_ISSUER@@` | `tower.issuer`, derived `https://<issuerBase>/oidc/<tower.cluster>` |
| `@@TOWER_JWKS_URL@@` | where `tower.issuer` serves its keys, from the one helper `apronlib.jwks_url` by `tower.issuerType`: `eks` `<issuer>/keys` (an EKS issuer is recognised by its shape when no type is set), `oidc` (Dex, discovery) `<issuer>/keys`, `kubeadm` `<issuer>/openid/v1/jwks`, `published` (the lab's hand-published issuer, the default for the derived `tower.issuer`) `<issuer>/jwks.json`, or `tower.jwksUrl` as given (`explicit`, and it wins over any type). An issuer of no known type with no URL is refused by `apron check` and `apron render`. Read by Clearance's `foreignCluster.jwksURL` and the Autopilot gateway's `TOWER_JWKS_URL` (both gateways and `autopilot-api`); empty without `tower.issuer` |
| `@@TOWER_NAMESPACE@@` | `tower.namespace`, derived `app-backstage-<tower.env>` (Airframe's `app-<app>-<env>`; env default `prod`) |
| `@@TOWER_BASE_URL@@` | `tower.baseUrl`, derived `http://backstage.<tower.cluster>.local` (optional) |
| `@@TOWER_HOST_ALIAS_IP@@` | `tower.hostAliasIP` - only when pods can't resolve Tower's hostname (optional, empty by default) |
| `@@TOWER_USER_INGESTOR@@`, `@@TOWER_USER_ACTOR@@` | the Kubernetes user Tower's `backstage-ingestor` / `tower-actor` become here: `hangar:<tower.cluster>:<sa>` (`tower.trust` structured, kubeadm's JWT authenticator), or `hangar:<tower.cluster>:system:serviceaccount:<tower.namespace>:<sa>` (`tower.trust: eks-oidc`, an EKS OIDC identity provider config with username prefix `hangar:<tower.cluster>:`) |
| `@@TOWER_CATALOG_RULES@@` | the RBAC rules (a JSON array on one line) granting read on the `catalog.hangar.io` XR kinds Tower reads, from the one list in `hack/tower_reads.py`. Rendered into `tower-local-catalog-reader` (`66-tower-access`, Tower's ServiceAccount) and `tower-catalog-reader` (`00-bootstrap/backstage-ingestor-rbac`, Tower's federated user), so the two cannot differ |
| `@@TOWER_USER_PROMETHEUS@@` | the same for Tower's cluster's `observability/kube-prometheus-stack-prometheus` (Thanos Receive) |

## Gateway (Traefik, every runtime)

| Token | Value from |
|---|---|
| `@@GATEWAY_NAMESPACE@@` | `gateway.namespace`, default `hangar-gateway` |
| `@@GATEWAY_NAME@@` | `gateway.name`, default `hangar` |
| `@@GATEWAY_SCHEME@@` | `gateway.scheme`, default `http` (runtime eks: `https`, TLS at the NLB) - URLs built on `<service>.<domain>` (Clearance, people-dex) |
| `@@TRAEFIK_SERVICE_TYPE@@` | `traefik.serviceType` - runtime: NodePort (kiac, kind), LoadBalancer (existing) |
| `@@TRAEFIK_HTTP_NODEPORT@@` / `@@TRAEFIK_HTTPS_NODEPORT@@` | `traefik.httpNodePort` / `httpsNodePort` (runtime; used only with `traefik.fixedNodePorts`) |
| `@@TRAEFIK_LB_CLASS@@` | `traefik.loadBalancer.class` - the Service's `loadBalancerClass` (runtime eks: `service.k8s.aws/nlb`) |
| `@@CI_COSCHEDULE@@` | `ci.coschedule`, owned by `runtimes/<type>.yaml` (`pipelineruns` on eks, `disabled` elsewhere): Tekton's `pipeline.coschedule`. A cluster.yaml that sets it is refused (docs/eks-runtime.md) |
| `@@CI_ZONE@@` | `<runtime.eks.region><ci.zoneSuffix>` (`us-east-1b`) when the runtime sets `ci.pinZone` (eks), the zone Tekton's affinity assistant is pinned to; empty otherwise (optional; only used under `#@if ci.pinZone`) |
| `@@CI_FSGROUP@@` | `ci.workspaceFsGroup`, owned by `runtimes/<type>.yaml` (65532 on every runtime): the fsGroup the tekton-workspace-fsgroup MutatingPolicy sets on TaskRun pods (EBS volumes mount root-owned) |
| `@@TRAEFIK_LB_TARGET_TYPE@@` | `traefik.loadBalancer.targetType`, owned by `runtimes/eks.yaml` (`ip`): the NLB's `nlb-target-type` annotation. On a runtime that does not state it, a cluster.yaml with `certificateArn` must set it and its value is rendered; it is empty only when nothing sets it (then unused: only under `#@if traefik.loadBalancer.certificateArn`) |
| `@@TRAEFIK_LB_ALPN_POLICY@@` | `traefik.loadBalancer.alpnPolicy`, owned by `runtimes/eks.yaml` (`HTTP2Preferred`): the NLB's `alpn-policy` annotation. As above: a cluster.yaml supplies it on a runtime that does not state it; empty only when nothing sets it (same `#@if`) |
| `@@NETPOL_CILIUM_ENTITY@@` | `networkPolicy.ciliumEntity`, owned by `runtimes/<type>.yaml` (`false` on eks, `true` elsewhere): whether a chart's NetworkPolicy matches the API server as Cilium's `kube-apiserver` entity |
| `@@TRAEFIK_LB_SCHEME@@` | `traefik.loadBalancer.scheme`, default `internet-facing` |
| `@@TRAEFIK_LB_CERT_ARN@@` | `traefik.loadBalancer.certificateArn` - ACM certificate; TLS ends at the NLB and 443 forwards to Traefik's `web` entrypoint |
| `@@TRAEFIK_LB_SOURCE_RANGES@@` | `traefik.loadBalancer.sourceRanges`, a YAML flow list - the Service's `loadBalancerSourceRanges` |

## Runtime (kind only)

| Token | Value from |
|---|---|
| `@@CALICO_VERSION@@` | `runtime.cni.version` (runtimes/kind.yaml, v3.29.1) |
| `@@KIND_POD_SUBNET@@`, `@@KIND_MAX_PODS@@` | `runtime.kind.podSubnet`, `runtime.kind.maxPods` |
| `@@CP_LEASE_DURATION@@`, `@@CP_RENEW_DEADLINE@@`, `@@CP_RETRY_PERIOD@@` | `runtime.controlPlane.leaderElection.leaseDuration` / `renewDeadline` / `retryPeriod` (60s/40s/10s on kind and kiac) |
| `@@KIND_HOST_HTTP_PORT@@`, `@@KIND_HOST_HTTPS_PORT@@` | `runtime.kind.hostHttpPort` / `hostHttpsPort` (80/443) |

## cert-manager (cluster.yaml `certManager:`; the component itself is `components.certManager`)

| Token | Value from |
|---|---|
| `@@CERT_MANAGER_DNS01_RECURSIVE_NAMESERVERS@@` | `certManager.dns01RecursiveNameservers` joined with commas (`1.1.1.1:53,8.8.8.8:53`): the recursive resolvers cert-manager's DNS-01 propagation self-check asks, and only them (docs/cert-manager.md). Only under `#@if certManager.dns01RecursiveNameservers`; unset, nothing renders |

## Versions (versions.yaml)

| Token | Value from |
|---|---|
| `@@AIRFRAME_CATALOG_VERSION@@` | `versions.airframe.catalog` |
| `@@AIRFRAME_REGISTRY_VERSION@@` | `versions.airframe.clusterRegistry` |
| `@@AIRFRAME_ANALYSIS_VERSION@@` | `versions.airframe.analysisCatalog` |
| `@@AIRFRAME_CHART_VERSION@@` | `versions.airframe.defaultChart` (cluster-defaults.yaml) |
| `@@GLIDEPATH_VERSION@@` | `versions.glidepath` |
| `@@TRUST_MANAGER_CHART_VERSION@@` | `versions.trustManager.chart`: jetstack's trust-manager chart, and the image's tag (components.trustManager) |
| `@@TRUST_MANAGER_IMAGE_DIGEST@@` | `versions.trustManager.imageDigest`: the trust-manager image index, by digest |
| `@@TRUST_MANAGER_PACKAGE_IMAGE_DIGEST@@` | `versions.trustManager.packageImageDigest`: the public-CA package image's index, by digest. Read only where the default package is on (`components.clearance` with `autopilot.peopleTls` and `autopilot.peopleTlsClusterCA`, SEC-2) |
| `@@ARGOCD_CHART_VERSION@@` | `versions.argocdChart` (the second Argo CD instance) |
| `@@ARGOCD_IMAGE_TAG@@` | `versions.argocdImageTag`: the second Argo CD instance's image tag; the same version as the vendored `01-argocd-platform/install.yaml` |
| `@@INFISICAL_BOOTSTRAP_IMAGE_TAG@@` | `infisical.bootstrapImageTag` |

## Profile sizing

| Token | Value from |
|---|---|
| `@@CNPG_REPLICAS@@` | `cnpg.replicas` (dev 2, prod 1) |
| `@@OBSERVABILITY_FULL@@` | `observability.full` (dev true, prod false) |
| `@@XR_NAMESPACE_SUFFIX@@` | derived: `cicd` on the control plane, `xrs` elsewhere (xr-requests target namespaces) |
| `@@XR_APP_NAMESPACE@@` | derived: `argocd` on the control plane, `argocd-apps` elsewhere |
| `@@AWS_ACCOUNT_ID@@` | `aws.accountId` (only with `components.cloudTargets`) |
| `@@RELEASE_SIGNERS@@` | `releaseSigning.signers`, a list of emails allowed to gitsign a released commit, rendered as a YAML flow list (`[]` when unset: every gitsign check fails closed until an admin fills it) - Glidepath's `releaseSigning.defaults.allowedCommitSigners` |
| `@@RELEASE_SIGNING_APPS@@` | `releaseSigning.githubMergeApps`, the apps whose GitHub-merge path is on, rendered as a YAML flow map `{<app>: {githubMerge: {enabled: true}}}` (`{}` when unset) - Glidepath's `releaseSigning.apps` |
| `@@ITSM_PROVIDER@@` | `itsm.provider` - Glidepath's change-management gate; the catalog's `itsm:` block renders only for `webhook` (optional) |
| `@@GLIDEPATH_REGISTRIES@@` | `registries.{ground,flight}.{host,namespace}`, Glidepath's Ground and Flight registries (ADR-0029), a YAML flow map; host defaults to `ghcr.io`, namespace to `""` (the GitHub owner) |
| `@@GLIDEPATH_REGISTRY_PULL_KEY@@` | `registries.pullCredentialKey`, the platform secret store's key of a registry credential that can only pull (Glidepath's `registryCredentials.pullKey`): every managed namespace but the pipeline namespaces gets it. Unset renders nothing, and all get the credential that can push. Needs `versions.glidepath: main` until a release has glidepath#408 |
| `@@GLIDEPATH_PROMOTION@@` | `promotion.enabled` / `promotion.pinDigest` (both default `false`), Glidepath's promotion switches (ADR-0029), a YAML flow map; includes `promoter: {repo}` when `promotion.promoter.repo` is set, and `gateLedger: {writer}` when `promotion.gateLedger.writer` is set (`direct` or `api`: who writes the gate ledger, glidepath docs/admin/api.md "Gate verdicts"; unset renders no key and the catalog's `direct` stands) |
| `@@GLIDEPATH_GUARDRAIL_OVERRIDES_BY_APP@@` | `releaseGuardrailOverridesByApp`, `{<app>: {<gate>: {required: false}}}`: gates that still run for that app but do not hold its release (glidepath release-guardrails.md "One app only"), a YAML flow map (`{}` when unset) |
| `@@GLIDEPATH_GATE_REPORTS@@` | `glidepath.gateReports.transport`, `{transport: configmap\|log}`: the catalog's `gateReports`, how api-compat-gate and policy-validation-gate hand their full report to comment-pr-check-result (`configmap`, the catalog's default, or `log`: the gate's own step log; pipeline trust T4, W-8), a YAML flow map; only used under `#@if glidepath.gateReports.transport`, so an unset cluster renders no key |
| `@@GLIDEPATH_GUARDRAIL_OVERRIDES@@` | `releaseGuardrailOverrides`, `{<gate>: {required: true|false}}`: the catalog's per-cluster `required` of a release gate (glidepath release-guardrails.md "Who sets it"), a YAML flow map; only used under `#@if releaseGuardrailOverrides`, so an unset cluster renders no key |
| `@@PAC_APPLICATION_NAME@@` | `pipelinesAsCode.applicationName` (default `Glidepath`), quoted: Pipelines-as-Code's `application-name`, the first half of every check run's name (`Glidepath / sast-`). Set in PaC's ConfigMap and the glidepath-catalog's `pipelinesAsCode.applicationName` together, which must match (glidepath docs/admin/github-app.md). Not the GitHub App's name |
| `@@GLIDEPATH_PROMOTER_REPO@@` | `promotion.promoter.repo`, the Flight promoter's dispatch repo (ADR-0029 phase 2; optional, the control plane's `promoter` block renders only when set) |
| `@@FLIGHT_PREFIX@@` | `registries.flight.{host,namespace}` as `<host>/<namespace>/`, the Flight images' prefix for upper-cluster admission (ADR-0029 phase 4; empty when no Flight namespace) |
| `@@FLIGHT_PROMOTER_SUBJECT_RE@@` | `promotion.promoter.repo`, as the promoter workflow's keyless identity regexp (`^https://github\.com/<repo>/\.github/workflows/promote\.yaml@refs/heads/main$`; empty when unset) |
| `@@FLIGHT_ADMISSION_ACTIONS@@` | `admission.flight.enforce`: `[Deny]`, else `[Audit, Warn]` |
| `@@FLIGHT_ADMISSION_FAILURE_POLICY@@` | `admission.flight.enforce`: `Fail`, else `Ignore` |
| `@@CERT_NAMES_ACTIONS@@` | `admission.certificateNames`: `warn` (default) gives `[Warn, Audit]`, `deny` gives `[Deny]`, `off` renders no policy (30-policy/cert-names, docs/cert-manager.md) |
| `@@FLIGHT_ALLOWED_PREFIXES@@` | `admission.flight.allowedPrefixes`, third-party image prefixes tenants may run on an upper cluster, a CEL/YAML list (`[]` when unset) |
| `@@GLIDEPATH_SOURCE_TASKS@@`, `@@GLIDEPATH_PUSHER_TASKS@@`, `@@GLIDEPATH_CLOUD_DEPLOYER_TASKS@@`, `@@GLIDEPATH_RECORD_WRITER_TASKS@@`, `@@GLIDEPATH_CLEARANCE_TASKS@@`, `@@GLIDEPATH_TEST_RUNNER_TASKS@@` | `versions.glidepathRunTasks.{sourceTasks,pusherTasks,cloudDeployerTasks,recordWriterTasks,clearanceTasks,testRunnerTasks}` as JSON maps of Pipeline to tasks (a CEL map literal): the per-task accounts glidepath-api's PipelineRun policy allows (`source-runner`, `image-pusher`, `glidepath-cloud-deployer`, and the T4 split accounts `release-record-writer`, `clearance-gate`, `test-runner`). The same lists as Glidepath's `cicdRunAdmission.*Tasks`; `apron render` refuses a render that differs from the pinned Glidepath's values (`hack/glidepath_tasks.py`) |
| `@@KYVERNO_TTL_INTERVAL@@` | `kyverno.ttlReconciliationInterval`, a duration in whole minutes or hours (default `1m`, the chart's; `profiles/dev.yaml` sets `5m`): Kyverno's cleanup controller's `features.ttlController.reconciliationInterval` (Helm chart 3.9.2, flag `--ttlReconciliationInterval`). A TTL-labelled object is deleted up to one interval after its TTL |
| `@@ARGOCD_RECONCILIATION_TIMEOUT@@`, `@@ARGOCD_RECONCILIATION_JITTER@@` | `argocd.reconciliationTimeout` and `argocd.reconciliationJitter` (unset = the key is left out and `argocd.light` or Argo CD's default stays): a duration of one number and one unit (`10m`, `90s`; the jitter may be `0s`). Both Argo CD instances' `argocd-cm` `timeout.reconciliation` and `timeout.reconciliation.jitter`; win over `argocd.light`'s 600s and 120s |
| `@@ARGOCD_WEBHOOK_HOST@@`, `@@ARGOCD_WEBHOOK_SECRET_KEY@@` | `argocd.webhook.host` and `argocd.webhook.secretRef.key` (empty while `argocd.webhook.enabled` is off; refused empty when it is on): the host of both instances' webhook HTTPRoutes (60-gateway-routes) and the Infisical secret their `argocd-secret` `webhook.github.secret` comes from |
| `@@ARGOCD_STATUS_PROCESSORS@@`, `@@ARGOCD_OPERATION_PROCESSORS@@` | `argocd.statusProcessors` and `argocd.operationProcessors` (unset = left out): whole numbers of at least 1, both instances' `argocd-cmd-params-cm` `controller.status.processors` and `controller.operation.processors`; win over `argocd.light`'s 10 and 5 |
| `@@KYVERNO_BACKGROUND_SCAN_INTERVAL@@` | `kyverno.backgroundScanInterval` (unset = the chart's `1h`): a duration of one number and one unit; Kyverno's `features.backgroundScan.backgroundScanInterval` (Helm chart 3.9.2, flag `--backgroundScanInterval`) |
| `@@KYVERNO_REPORTS_RESYNC_PERIOD@@` | `kyverno.reportsResyncPeriod` (unset = the chart's `15m`): a duration of one number and one unit; `reportsController.resyncPeriod` (Helm chart 3.9.2, flag `--resyncPeriod`), only where the reports controller runs (`isControlPlane`) |
| `@@AGENTRUN_REAPER_SCHEDULE@@` | `autopilot.reaperSchedule`, a cron expression (default `7-59/10 * * * *`): the AgentRun reaper CronJob. Every platform CronJob has its own minute of the hour (Glidepath's `cronSchedules`, `clearance.targets.schedule` at minute 3, this at minute 7), none on :00/:30 |
| `@@GLIDEPATH_RUN_SHAPE_ACTIONS@@` | `glidepath.runShape`: `deny` (default) gives `[Deny]`, `warn` gives `[Warn, Audit]`; the control plane's `cicdRunAdmission.shapeActions` and `noTaskRunsActions` (Glidepath's `cicd-run-shape` and `cicd-run-no-taskruns` bindings) |
| `@@GLIDEPATH_REF_PROTECTION@@` | `glidepath.refProtection`: `"required"` (default) or `"off"` (quoted JSON), the glidepath-catalog's `refProtection.mode` |
| `@@GLIDEPATH_GATE_CONCURRENCY@@` | `glidepath.gateConcurrency` (unset = no limit, the key is left out): a whole number of at least 1, the control plane's `pipelinesAsCode.concurrencyLimit`, which sets Pipelines-as-Code's `concurrency_limit` on every app's two Repository CRs |
| `@@GLIDEPATH_GITOPS_PROVENANCE@@` | `glidepath.gitopsRepoProvenance` (unset = the key is left out): `default_branch` or `source`, the control plane's `pipelinesAsCode.gitopsRepoProvenance`, which sets Pipelines-as-Code's `pipelinerun_provenance` on every app's `gitops-<app>` Repository CR only |
| `@@GLIDEPATH_GATE_MODE@@` | `glidepath.gateMode` (unset = the key is left out): `fanout` or `orchestrated`, the control plane's `gates.mode` for every app. `orchestrated` needs `glidepath.gitopsRepoProvenance: default_branch` |
| `@@GLIDEPATH_GATE_PARALLELISM@@` | `glidepath.gateParallelism` (unset = the key is left out): a whole number from 1 to 99, the control plane's `gates.parallelism` |
| `@@GLIDEPATH_SOURCE_TASK_PIPELINES@@` | the keys of `versions.glidepathRunTasks.sourceTasks`, a JSON list: the Pipelines whose runs glidepath-api must start with the source-runner entries |
| `@@GLIDEPATH_API_STORAGE_CLASSES@@` | `glidepath.runStorageClasses` (default none), a JSON list: the `storageClassName`s a run glidepath-api starts may name in a workspace volumeClaimTemplate (unset is always allowed) |
| `@@GLIDEPATH_SOURCE_ISOLATION_ACTIONS@@` | `glidepath.sourceIsolation`: `deny` (default) gives `[Deny]`, `warn` gives `[Warn, Audit]`; the validationActions of glidepath-api's source-isolation policy AND the control plane's `cicdRunAdmission.sourceIsolationActions` (Glidepath's `cicd-run-source-isolation`), flipped together |
| `@@CLEARANCE_GATE_ARGOCD_SA@@` | `clearance.gate.argocdServiceAccount` as `<namespace>/<name>` (default `argocd-apps/argocd-application-controller`): the agent chart's `argocd.applicationControllerServiceAccount`, the one identity its admission policy (`admission.enabled`) lets write a protected namespace |
| `@@CLEARANCE_GATE_WAIT_IMAGE@@` | `versions.clearance.waitImage` (the same digest the CMP injects), the agent's `waitJob.image`, the image its admission policy exempts as the injected PreSync Job and its exception scan recognises; required with `clearance.gate.enabled` |
| `@@CLEARANCE_GATE_PREVIOUS_WAIT_IMAGE@@` | the agent chart's `waitJob.previousImage`: `versions.clearance.previousWaitImage`, rendered only under `#@if _agentWaitPreviousImage` (the gate and its agent on, `previousWaitImage` set, agent chart 0.56.0 or later; I-59), so the agent and its grant-expiry webhook accept a held wait Job on the previous image as the exemption does |
| `@@CLEARANCE_GATE_WAIT_CA_CONFIGMAP@@` | `clearance.gate.waitCAConfigMap` (a ConfigMap name, the trust-manager Bundle's target): the one ConfigMap the wait Job's optional `clearance-ca` volume (item `ca.crt`, mounted read-only at `/etc/clearance-ca`) may name in `clearance-protected-writes`' exemption - only under `#@if clearance.gate.waitCAConfigMap`; unset, the policy is unchanged |
| `@@CLEARANCE_GATE_STATUS_URL@@` | `clearance.gate.statusURL` (W-23; clearance 0.67.0): the wait Job's `CLEARANCE_STATUS_URL`, the base URL it reads the core's `/readyz` from (`clearance-core-status`). Pinned in `clearance-protected-writes`' exemption and the agent's `waitJob.statusURL` under `#@if clearance.gate.statusURL`; given to the plugin only under `#@if clearance.gate.statusURLInject`. Unset: nothing changes |
| `@@CLEARANCE_GATE_TRUSTED_KEYS@@`, `@@CLEARANCE_GATE_TRUSTED_KEYS_ENV@@` | `clearance.gate.trustedKeyThumbprints` (clearance 0.77.0): the agent's `trustedKeys.thumbprints` as a JSON list, only under `#@if clearance.gate.trustedKeyThumbprints`; comma separated as the plugin sidecars' `CLEARANCE_TRUSTED_KEY_THUMBPRINTS`, only under `#@if clearance.gate.trustedKeysInject`. Unset: nothing changes |
| `@@CLEARANCE_GATE_CA_CONFIGMAP@@` | `clearance.gate.caConfigMap` (a ConfigMap name, key `ca.crt`; the cluster CA's `hangar-cluster-ca`): the plugin sidecars' `CLEARANCE_CA_FILE` mount (in `argocd-apps`) and the agent's `tls.caConfigMap` (in `clearance-system`) and the target registry publisher's `clearance-ca` volume and `SSL_CERT_FILE` (`59-clearance-targets`), extra roots for an https `clearance.gate.url` and `agent.apiURL`. Only under `#@if clearance.gate.caConfigMap` |
| `@@REGISTRY_PULL_KEY@@` | `admission.flight.pullFromFlight`: the Infisical key tenant `registry-credentials` reads, `flight-registry-read-dockerconfigjson` when true, else `registry-credentials-dockerconfigjson` |
| `@@ITSM_WEBHOOK_URL@@` | `itsm.webhookUrl`, the change tool's webhook (optional; the lab's mock is `http://itsm-mock.platform-system.svc.cluster.local:8080/webhook`) |
| `@@AUTOPILOT_PEOPLE@@` | `autopilot.people`, the GitHub logins that may sign in to Clearance as a person through people-dex (comma-separated; empty lets nobody in) - the gateway's `CLEARANCE_OIDC_ALLOWED_USERS` |
| `@@AUTOPILOT_CUSTOM_IMAGES@@` | `autopilot.customImages`, globs a definition's `runtime.image` may match beyond the runtime catalog (custom images built for an agent's own repo, e.g. `ghcr.io/jfillman/*@sha256:*`); comma-separated; rendered only when set - `RUNTIME_IMAGES_EXTRA` on the gateway and its read API |
| `@@AUTOPILOT_GO_IMAGE@@` | `<registry.host>/<registry.owner>/autopilot-gateway-go:<autopilot.gateway.go.tag>@<autopilot.gateway.go.digest>`, the Go gateway image (rendered only with `autopilot.gateway.implementation: go`; empty otherwise) |
| `@@AUTOPILOT_GO_MIGRATE_JOB@@` | `autopilot-gateway-migrate-<tag without gateway-go->-<first 8 hex of the digest>` (dots to dashes), the migrate Job's name: a Job's pod template is immutable, so a new Go image is a new Job (rendered only with `autopilot.gateway.go.migrateJob`) |
| `@@AUTOPILOT_GO_READER_SECRET@@` | `autopilot.gateway.go.readerSecret`, default `autopilot-pg-reader`: the Secret (key `uri`) holding the read API's read-only DSN (`GATEWAY_API_DSN`); never created here |
| `@@AUTOPILOT_GO_BROKER_URL@@` | `autopilot.gateway.go.brokerUrl`: the installation-token broker (`BROKER_URL`; the Go gateway has no default) |
| `@@AUTOPILOT_GO_GITHUB_OWNERS@@` | `autopilot.gateway.go.githubOwners`, comma-separated: `GITHUB_OWNERS` |
| `@@AUTOPILOT_GO_AIRFRAME_OWNER@@` | `autopilot.gateway.go.airframeOwner`: `AIRFRAME_OWNER` (rendered only when set; one of the GitHub owners) |
| `@@AUTOPILOT_GO_UPPER_CLUSTERS@@` | `autopilot.gateway.go.airframeUpperClusters`, comma-separated: `AIRFRAME_UPPER_CLUSTERS` |
| `@@AUTOPILOT_GO_XR_NAMESPACES@@` | `autopilot.gateway.go.agentXRs.namespaces`, comma-separated: `AGENT_XRS_NAMESPACES`, the namespaces whose Agent XRs may define agents |
| `@@AUTOPILOT_GO_XR_NAMES@@` | `autopilot.gateway.go.agentXRs.names` (`agent: namespace`), as `agent=namespace,...`: `AGENT_XRS_NAMES` (rendered only when set) |
| `@@AUTOPILOT_GO_DELEGATES@@` | Tower's backend (`<tower.cluster>/<tower.namespace>/backstage-ingestor`, when there is a Tower) and `autopilot.gateway.go.delegates`: `AUTOPILOT_DELEGATES` on the Go gateway's read API |
| `@@AUTOPILOT_GO_SERVE_DELEGATES@@` | `@@AUTOPILOT_GO_DELEGATES@@`, then with `autopilot.gateway.go.preflight.enabled` `<namespace>/pipeline-runner` for each of `preflight.namespaces`: `AUTOPILOT_DELEGATES` on the Go gateway (serve) |
| `@@AUTOPILOT_PREFLIGHT_GATEWAY_URL@@` | the Go gateway's in-cluster URL, `http://autopilot-gateway.autopilot-system.svc:8080`: glidepath-catalog `agentPreflight.gatewayUrl`. Only under `#@if _autopilotPreflight` |
| `@@AUTOPILOT_PREFLIGHT_ON_BEHALF_OF@@` | `autopilot.gateway.go.preflight.onBehalfOf` (`user:<name>`): glidepath-catalog `agentPreflight.onBehalfOf`. Only under `#@if _autopilotPreflight` |
| `@@AUTOPILOT_PREFLIGHT_NAMESPACES@@` | `autopilot.gateway.go.preflight.namespaces` as a flow list: the namespaces of the gateway's ingress rule for the preflight Task's pods. Only under `#@if _autopilotPreflight` |
| `@@AUTOPILOT_GO_NOTIFIERS@@` | Tower's backend and `autopilot.gateway.go.notifiers`: the Go read API's `GATEWAY_API_NOTIFIERS` |
| `@@AUTOPILOT_GO_AUDITORS@@` | `autopilot.people` as principals and `autopilot.gateway.go.auditors`: the Go read API's `GATEWAY_API_AUDITORS` |
| `@@AUTOPILOT_GO_API_SERVER_RULES@@` | `autopilot.gateway.go.egress.apiServerCIDRs` as a YAML flow list of `ipBlock` peers: the API server, in the Go egress policies |
| `@@AUTOPILOT_GO_EXTRA_EGRESS_RULES@@` | `autopilot.gateway.go.egress.extraCIDRs` as a YAML flow list of `ipBlock` peers (rendered only when set): more HTTPS destinations, such as a Tower on a private network |
| `@@AUTOPILOT_RUNTIME_CLASSES@@` | `autopilot.hardenedRuntime` (only `gvisor`), as `{"hardened":"gvisor"}`; `{}` when unset - function-agentrun's `HANGAR_RUNTIME_CLASSES`. The same key renders `55-autopilot/sandbox-runtime/` (the RuntimeClass), so the two cannot disagree |
| `@@AUTOPILOT_PEOPLE_PRINCIPALS@@` | the same people as Clearance principals (`user:<login>`, comma-separated): the gateway read API's auditors (`GATEWAY_API_AUDITORS`) |
| `@@RELEASE_MERGERS@@` | `releaseSigning.mergers`, GitHub logins whose PR merge counts once an app turns the GitHub-merge path on (`[]` when unset) - Glidepath's `releaseSigning.defaults.githubMerge.allowedMergers` |

## Clearance (55-clearance, cluster.yaml `clearance:`; each key falls back to the `autopilot:` key it replaced)

| Token | Value from |
|---|---|
| `@@CLEARANCE_CHART_VERSION@@` | `versions.clearance.chart`, the clearance chart's version (OCI, `<registry>/<owner>/charts/clearance`) |
| `@@CLEARANCE_IMAGE_DIGEST@@` | `versions.clearance.imageDigest`, the image index the chart's default tag is pinned to |
| `@@CLEARANCE_NAMESPACE@@` | `clearance.namespace`, default `clearance-system` (hangar-dev too since R-10d; it was `autopilot-system` before): where the core, clearance-api, clearance-pg and the ledger volume run. The Autopilot gateway stays in `autopilot-system` |
| `@@CLEARANCE_WEB_IDP_PEERS@@` | `clearance.web.idpCidrs` (default `["0.0.0.0/0"]`) as NetworkPolicy `ipBlock` peers: where the web UI's pod reaches its IdP (people-dex through the Gateway, port 443); only under `#@if clearance.web.enabled` |
| `@@AUTOPILOT_CLEARANCE_CORE_URL@@`, `@@AUTOPILOT_CLEARANCE_API_URL@@`, `@@AUTOPILOT_CLEARANCE_CA_CONFIGMAP@@` | `autopilot.gateway.clearanceCoreURL` / `clearanceApiURL` (default the in-cluster https core and clearance-api on 8443 with the cluster CA, SEC-11; the http 8080 Services when `clearance.tls.enabled` or the cluster CA is off) and `autopilot.gateway.clearanceCAConfigMap` (default `hangar-cluster-ca`; mounted as `CLEARANCE_CA_FILE` on the gateway and read API; read only under its `#@if`) |
| `@@GLIDEPATH_CLEARANCE_URL@@`, `@@GLIDEPATH_CLEARANCE_CA_CONFIGMAP@@` | `glidepath.clearanceUrl` (the catalog's `agentGates.clearanceUrl`; default the in-cluster https core on 8443 with the cluster CA, SEC-11, else the http 8080 Service) and `glidepath.clearanceCAConfigMap` (its `agentGates.clearanceCAConfigMap`; default `hangar-cluster-ca`; empty for none) |
| `@@CLEARANCE_GATEWAY_POD_NAMES@@` | `clearance.gatewayPodNames`, default `["autopilot-gateway"]`: the gateway pods' `app.kubernetes.io/name` values the core's and api's NetworkPolicies admit from `autopilot-system` |
| `@@CLEARANCE_PG_CPU_REQUEST@@`, `@@CLEARANCE_PG_MEMORY_REQUEST@@`, `@@CLEARANCE_PG_MEMORY_LIMIT@@`, `@@CLEARANCE_PG_PARAMETERS@@`, `@@CLEARANCE_PG_PRIMARY_LEASE@@` | `clearance.postgres.cpuRequest` (default `250m`; no CPU limit), `.memoryRequest` (`512Mi`), `.memoryLimit` (`768Mi`), `.parameters` (merged over `shared_buffers: 128MB`, `effective_cache_size: 384MB`, `work_mem: 8MB`) and `.primaryLease` (merged over `leaseDurationSeconds: 60`, `renewDeadlineSeconds: 40`, `retryPeriodSeconds: 15`): the sizing and primary-lease timings of clearance-pg (CloudNativePG 1.30 `.spec.primaryLease`) |
| `@@CLEARANCE_BACKUP_SCHEDULE@@`, `@@CLEARANCE_BACKUP_KEEP@@`, `@@CLEARANCE_BACKUP_STORAGE_SIZE@@` | `clearance.backup.schedule` (default `17 2 * * *`), `.keep` (default 7 dumps) and `.storageSize` (default `5Gi`): the nightly pg_dump of clearance-pg, rendered with `clearance.backup.enabled` |
| `@@CLEARANCE_PROVIDERS@@` | the registered runtime provider, the Autopilot gateway (`autopilot-system/autopilot-gateway`; version `versions.autopilot.gateway`, `"definitions": true`), a YAML flow list |
| `@@CLEARANCE_VERIFIERS_LIST@@` | `app-*-cicd/pipeline-runner` (Glidepath's gate checks; `app-*-cicd/clearance-gate` is added via `clearance.verifiers` during W-8), `github:<glob>` for each `clearance.githubWorkflows` entry, and `clearance.verifiers` |
| `@@CLEARANCE_DELEGATES_LIST@@` | Tower's backend (`<tower.cluster>/<tower.namespace>/backstage-ingestor`) when `tower.cluster` is set, plus `clearance.delegates` |
| `@@CLEARANCE_NOTIFIERS_LIST@@` | the same Tower backend plus `clearance.notifiers`: clearance-api's notifiers |
| `@@CLEARANCE_OBSERVATION_READERS_LIST@@` | the same Tower backend plus `clearance.observationReaders`: clearance-api's observation readers (machine pollers of coverage and observations only) |
| `@@CLEARANCE_PEOPLE_LIST@@` | `clearance.people` (else `autopilot.people`): people-dex logins the core and clearance-api accept |
| `@@CLEARANCE_ADMINS_LIST@@` | `clearance.admins` (else the people) as `user:<login>`: who may deny any held change and open break-glass windows |
| `@@CLEARANCE_PROTECTED_ENVIRONMENTS_LIST@@` | `clearance.protectedEnvironments`, `<cluster glob>/<env glob>` entries the gate protects (D30); any other environment clears at tier 0. Empty (the default): every environment is protected |
| `@@CLEARANCE_GATE_RELEASE_STAMPS_LIST@@` | `clearance.gateReleaseStamps` (default: the Airframe chart's version label on the object and its pod template, and the `hangar.io/release-id` annotation): the JSON pointers a release stamps, which the gate does not count as changes |
| `@@CLEARANCE_GATE_OUTSIDE_GROUPS_LIST@@` | `clearance.gateOutsideGroups` (default `["group:default/admins"]`): the groups whose members count as the outside approver a tier-3 change needs (one from the owner group, one from these; never the proposer, never one person twice) |
| `@@CLEARANCE_AUDITORS_LIST@@` | `clearance.auditors` (else the people) as `user:<login>`, then `clearance.extraAuditors` verbatim (principal globs such as `clearance-system/clearance-observe-aws`): clearance-api's auditors; with `autopilot.gateway.go.preflight.clearanceAuditor` the Go gateway's principal `autopilot-system/autopilot-gateway` last |
| `@@CLEARANCE_SESSION_READERS_LIST@@` | the Go gateway's principal `autopilot-system/autopilot-gateway` with `autopilot.gateway.go.preflight.clearanceSessionReader` (chart 0.76.0+, `api.sessionReaders`; only under `#@if _autopilotSessionReader`), else `[]` |
| `@@CLEARANCE_GITHUB_WORKFLOWS_LIST@@` | `clearance.githubWorkflows` (else `autopilot.githubWorkflows`): globs on a GitHub Actions OIDC token's `sub` that may `clearance register` |
| `@@CLEARANCE_RUNTIME_IMAGES_LIST@@` | `autopilot.customImages`, as the gate's `runtimeImagesExtra` |
| `@@CLEARANCE_TRUSTED_REGISTRIES_LIST@@` | `clearance.trustedRegistries`, default `[<registries.flight.host>/<registries.flight.namespace>/]` (decided 2026-11-03): an image bump from them is tier 1, from anywhere else tier 2; each ends in `/` |
| `@@CLEARANCE_GATE_ENV_REGEX@@` | the environments the Argo CD gate covers, from `clearance.protectedEnvironments` (`<cluster glob>/<env glob>`; empty: every environment), as one regex over `<cluster>/<env>` with no backslashes (`render.py` `_glob_regex`) - only under `#@if clearance.gate.enabled` |
| `@@CLEARANCE_GATE_APP_REGEX@@` | `clearance.gate.apps` as one regex over the app name; empty: every app; `^$` (no app) with `clearance.gate.tenantPlugin: false` |
| `@@CLEARANCE_GATE_HOST_ALIASES@@` | `clearance.gate.hostAlias` as the chart's `hostAliases` list (argocd-apps' `global.hostAliases`) |
| `@@CLEARANCE_FOREIGN_SERVICE_ACCOUNTS_LIST@@` | Tower's backend and `clearance.foreignServiceAccounts`: the other cluster's `<namespace>/<sa>` globs the core and clearance-api accept |
| `@@CLEARANCE_FOREIGN_CLUSTERS_JSON@@` | AW-7: the chart's `foreignClusters` (the core's `CLEARANCE_FOREIGN_CLUSTERS`), a JSON list of `{cluster, issuer, jwksURL, serviceAccounts}`: Tower's cluster (with the list above) first, then every other cluster the fleet's `clusters.yaml` (beside `cluster.yaml`) records with `clearance: {gate: true}`, its `serviceAccountIssuer`, its key set from `apronlib.jwks_url` and `clearance.serviceAccounts` (default: the repo-server `argocd-apps/argocd-apps-repo-server`, the agent `clearance-system/clearance-argocd-agent`, plus `<ns>/default` for each namespace in `clearance.waitNamespaces`, the wait Job's account). Only under `#@if fleetForeignClusters`; with no such record the single `foreignCluster` renders as before |
| `@@CLEARANCE_FEED_READERS_LIST@@` | `clearance.feedReaders`: `{principal, cluster}` entries that read a cluster's grant feed |
| `@@CLEARANCE_AGENT_CHART_VERSION@@`, `@@CLEARANCE_AGENT_IMAGE_REPOSITORY@@`, `@@CLEARANCE_AGENT_IMAGE_TAG@@` | `versions.clearance.argocdAgentChart` and `argocdAgentImage`, the digest carried in the tag |
| `@@CLEARANCE_AGENT_SERVICE_ACCOUNT@@` | the name part of `clearance.gate.agentServiceAccount` (`clearance-system:<name>`): the agent chart's `serviceAccount.name` - only under `#@if clearance.gate.agentServiceAccount` |
| `@@CLEARANCE_AGENT_ENVIRONMENT@@` | `clearance.gate.agent.environment` (a DNS label): the agent's `environment`, for a protected namespace with no `clearance.hangar.io/environment` label - only under `#@if clearance.gate.agent.environment` |
| `@@CLEARANCE_AGENT_OWNED_NAMESPACES@@`, `@@CLEARANCE_AGENT_OWNED_PROJECTS@@` | `clearance.gate.agent.ownedProject.create`: the Namespace per `protectedNamespaces` entry and the AppProject per `projects` entry (destinations: those namespaces; `sourceRepos`, default this cluster's gitops repository), as YAML documents - only in `56-clearance-gate/agent/owned.yaml`, which renders only with the setting. Empty otherwise |
| `@@CLEARANCE_AGENT_API_URL@@`, `@@CLEARANCE_AGENT_PROJECTS@@`, `@@CLEARANCE_AGENT_PROTECTED_NAMESPACES@@`, `@@CLEARANCE_AGENT_HOST_ALIASES@@` | `clearance.gate.agent` and `clearance.gate.hostAlias` plus clearance-api's host; with `clearance.gate.agent.rule`, an unset `projects` / `protectedNamespaces` is the rule's literal projects / namespaces |
| `@@CLEARANCE_AGENT_CORE_URL@@` | `clearance.gate.agent.coreURL`, else `clearance.gate.url` (else the in-cluster http core): the agent chart's `coreURL`, apart from the wait Job's `waitJob.url` (`clearance.gate.url`) |
| `@@CLEARANCE_AGENT_GRANT_EXPIRY@@` | `clearance.gate.agent.grantExpiry` as the agent chart's `grantExpiry` (a JSON flow mapping): `enabled`, `enforce` (`mode: enforce`), `acceptResidualRisk` when set, and `argocdUser` (`clearance.gate.argocdServiceAccount`, default `argocd-apps:argocd-application-controller`) when enabled - only under `#@if clearance.gate.agent.grantExpiry` (I-44, agent chart 0.55.0+) |
| `@@CLEARANCE_AGENT_STATUS_HEARTBEAT@@` | `clearance.gate.agent.statusHeartbeat` (one unit: `90s`, `5m`, `1h`): the agent chart's `statusHeartbeat` - only under `#@if clearance.gate.agent.statusHeartbeat` |
| `@@CLEARANCE_AGENT_GATE_RULE@@` | `clearance.gate.agent.rule` verbatim, as a JSON flow mapping: the agent chart's `gateRule` (W-42, agent chart 0.56.0+) - only under `#@if clearance.gate.agent.rule`; `apron check` validates it |
| `@@CLEARANCE_AGENT_GATE_RULE_OPTIONS@@` | `clearance.gate.agent.ruleOptions` (the keys set), as a JSON flow mapping: the agent chart's `gateRuleOptions` - only under `#@if clearance.gate.agent.ruleOptions` |
| `@@CLEARANCE_GATE_PREVIOUS_URL@@` | `clearance.gate.previousURL`: the agent chart's `waitJob.previousURL`, read by the chart's admission exemption and the grant-expiry webhook - only under `#@if clearance.gate.previousURL` |
| `@@ALLOWED_CHART_REPOS_LIST@@` | `allowedChartRepos` (JSON list, may be empty): chart repositories besides Airframe's that every tenant AppProject allows |
| `@@CLEARANCE_GATE_CHART_REPOS@@` | the plugin's chart allow list: the cluster's airframe repository plus `allowedChartRepos`, comma-separated - only under `#@if clearance.gate.enabled` |
| `@@CLEARANCE_GATE_URL@@` | `clearance.gate.url`, default `http://clearance-core.<clearance namespace>.svc:8080`: the core as the plugin sidecar and the PreSync wait Job reach it |
| `@@CLEARANCE_GATE_HOST_ALIAS@@` | `clearance.gate.hostAlias` (`ip=host[,host]`, may be empty): a hostAlias for the wait Job's pod when the core is on another cluster (hangar-prod to hangar-dev) |
| `@@CLEARANCE_PRODUCT_DOMAIN@@` | `clearance.productDomain` (a lower-case DNS name): the clearance, agent and observe-k8s charts' `productDomain` and the plugin sidecars' `CLEARANCE_PRODUCT_DOMAIN` (clearance N-7, `docs/product-domain.md`) - only under `#@if clearance.productDomain`; `apron check` requires it where Clearance runs |
| `@@CLEARANCE_GATE_FS_SANDBOX@@` | `clearance.gate.fsSandbox` (`try`, `require` or `off`): the plugin sidecars' `CLEARANCE_CMP_FS_SANDBOX` - only under `#@if clearance.gate.enabled and clearance.gate.fsSandbox`; unset, no env is rendered and the plugin default (`try`) applies |
| `@@CLEARANCE_CMP_IMAGE@@` | `versions.clearance.cmpImage`: the plugin sidecar image (`clearance-cmp`, by digest); required with `clearance.gate.enabled` |
| `@@CLEARANCE_CMP_CANARY_IMAGE@@` | `clearance.gate.canary.image`: the canary sidecar's image (`clearance-cmp`, by digest) - only under `#@if clearance.gate.enabled and clearance.gate.canary.image` |
| `@@CLEARANCE_PLUGIN_NAME@@` | the ApplicationSet's `plugin.name`: `clearance`, or with `clearance.gate.canary` a template expression that gives `clearance-canary` to the apps in `clearance.gate.canary.apps` and `clearance` to the rest |
| `@@CLEARANCE_WAIT_IMAGE@@` | `versions.clearance.waitImage`: the PreSync wait Job's image (`clearance-wait`, by digest); required with `clearance.gate.enabled` |
| `@@CLEARANCE_ROLLOUT_ORDER_CHECKS@@` | the rollout-order hook's checks (I-77; README.md, "Rollout order for Clearance releases"), one JSON document as a YAML double-quoted string: `waitImage`, the repo-server and sidecar it reads, the policies (`clearance-protected-writes`, and `flight-only-images` with Flight admission) and the agent (`versions.clearance.argocdAgentImage` as the agent Application sets it, and its Deployments) - only under `#@if _rolloutOrder` |
| `@@CLEARANCE_ROLLOUT_ORDER_DEPLOYMENTS@@` | the Deployment names the hook's ClusterRole may `get` (the repo-server, and with `clearance.gate.agent` the agent and, with `grantExpiry.enabled`, `clearance-grant-expiry`) - only under `#@if _rolloutOrder` |
| `@@CLEARANCE_ROLLOUT_ORDER_TIMEOUT@@`, `@@CLEARANCE_ROLLOUT_ORDER_DEADLINE@@` | how long the hook waits (600 s) and its Job's `activeDeadlineSeconds` (that plus 120 s) - only under `#@if _rolloutOrder` |
| `@@CLEARANCE_LEDGER_KEY_SECRET@@` | `clearance.ledger.keySecret`, default `hangar-ledger-<cluster name>-key`: the Infisical secret holding the log's signing key (private; the owner puts it there) - only under `#@if clearance.ledger.enabled` |
| `@@CLEARANCE_LEDGER_WITNESS_POLICY@@` | `clearance.ledger.witnesses` (`{name, vkey, url}`; the vkey is the witness's cosignature key, type 0x04, checked) as the chart's `ledger.witnessPolicy`, a JSON string: a `witness <name> <vkey> <url>` line each, then `quorum <name>` (one witness) or `group witnesses <clearance.ledger.quorum, default all> <names>` and `quorum witnesses` |
| `@@CLEARANCE_LEDGER_RETIRED_KEYS@@` | `clearance.ledger.retiredKeys` (log vkeys of keys rotated out), one per line as a JSON string; `""` when none |
| `@@CLEARANCE_LEDGER_EGRESS@@` | the core's egress to the witnesses (`ledger.egress`): their port(s), and the `/32` of `clearance.ledger.hostAlias`'s address when set |
| `@@CLEARANCE_LEDGER_HOST_ALIASES@@` | `clearance.ledger.hostAlias` (`ip=host[,host]`) as the core's `hostAliases` list, used when the cluster has no `tower.hostAliasIP` |
| `@@CLEARANCE_LEDGER_TOWER_HOSTNAMES_MORE@@` | The witness's hostnames when `clearance.ledger.hostAlias` has Tower's address: Kubernetes merges hostAliases by ip, so they join Tower's entry instead of adding one |
| `@@CLEARANCE_LEDGER_HOST_ALIASES_MORE@@` | the same entry as `, {...}` appended to the core's Tower host alias; empty (optional) unless the ledger is on with a hostAlias, so a cluster without the ledger renders what it did before |
| `@@CLEARANCE_LEDGER_CHECKPOINT_INTERVAL@@`, `@@CLEARANCE_LEDGER_STALL_AFTER@@` | `clearance.ledger.checkpointInterval`, `stallAfter` (Go durations; each line renders only when set) |
| `@@CLEARANCE_LEDGER_TIER3_WAIT@@` | `clearance.ledger.tier3Wait`, default `true`: a tier 3 change waits while evidence cannot be checkpointed |
| `@@CLEARANCE_LEDGER_STORAGE_SIZE@@`, `@@CLEARANCE_LEDGER_STORAGE_CLASS@@` | `clearance.ledger.storage.size` (default `1Gi`) and `storageClass` (line renders only when set): the log's ReadWriteOnce volume |
| `@@CLEARANCE_OBSERVE_CHART_VERSION@@`, `@@CLEARANCE_OBSERVE_IMAGE_REPOSITORY@@`, `@@CLEARANCE_OBSERVE_IMAGE_TAG@@` | `versions.clearance.observeK8sChart` and `observeK8sImage` (by digest; the digest pin goes in the tag) - only under `clearance.observe.enabled` |
| `@@CLEARANCE_OBSERVE_CORE_URL@@`, `@@CLEARANCE_OBSERVE_CA_CONFIGMAP@@` | `clearance.observe.coreURL` (else `clearance.gate.url`, else the in-cluster http core) and `clearance.observe.caConfigMap` (the chart's `tls.caConfigMap`; read only under its `#@if`) |
| `@@CLEARANCE_OBSERVE_PROTECTED_NAMESPACES@@`, `@@CLEARANCE_OBSERVE_SERVICE_IP@@` | `clearance.observe.protectedNamespaces` and `serviceIP` (checked when on) |
| `@@CLEARANCE_OBSERVE_KUBELET_NODES@@` | `clearance.observe.kubeletNodes`, a JSON list; empty when unset |
| `@@CLEARANCE_OBSERVE_ARGOCD_NAMESPACE@@`, `@@CLEARANCE_OBSERVE_ARGO_SUBJECT@@` | `clearance.observe.argocdNamespace`, default `argocd` on the control plane and `argocd-apps` elsewhere, and its application controller's subject |
| `@@CLEARANCE_OBSERVE_ARGO_SA@@` | the same controller as `<namespace>/argocd-application-controller`: the observe-k8s chart's `argocd.applicationControllerServiceAccount` (clearance OS-10), only under `#@if _observeOwnDefaults` (`versions.clearance.observeK8sChart` 0.69.0 or later), where it replaces `rules.argoControllerSubject` |
| `@@CLEARANCE_OBSERVE_GOVERNED_NAMESPACES@@` | the namespaces the observe-k8s chart governs, as a JSON list: `clearance.observe.protectedNamespaces`, the Argo CD namespace, then `kube-system` (the `rules.extraGovernedNamespaces` the template sets), unique. The `calico-cni-pod-status` noise rule Apron carries from OS-10 on names them; only under `#@if _observeOwnDefaults` |
| `@@CLEARANCE_OBSERVE_PLATFORM_GITOPS_SUBJECTS@@`, `@@CLEARANCE_OBSERVE_PLATFORM_GITOPS_NAMESPACES@@` | JSON lists: the platform Argo CD instance's application controller and its Applications' namespace (`clearance.observe.platformGitopsNamespace`, default `argocd` off the control plane, empty on it and when it equals the tenant instance's namespace) |
| `@@CLEARANCE_OBSERVE_AWS_CHART_VERSION@@`, `@@CLEARANCE_OBSERVE_AWS_IMAGE_REPOSITORY@@`, `@@CLEARANCE_OBSERVE_AWS_IMAGE_TAG@@` | `versions.clearance.observeAWSChart` and `observeAWSImage` (by digest; the digest pin goes in the tag) - only under `clearance.observeAWS.enabled` |
| `@@CLEARANCE_OBSERVE_AWS_API_URL@@`, `@@CLEARANCE_OBSERVE_AWS_CORE_URL@@`, `@@CLEARANCE_OBSERVE_AWS_CA_CONFIGMAP@@` | `clearance.observeAWS.apiURL` (else the in-cluster http clearance-api), `coreURL` (else `clearance.gate.url`) and `caConfigMap` (the chart's `tls.caConfigMap`; read only under its `#@if`) |
| `@@CLEARANCE_OBSERVE_AWS_ACCOUNT@@`, `@@CLEARANCE_OBSERVE_AWS_REGION@@` (default `us-east-1`), `@@CLEARANCE_OBSERVE_AWS_QUEUE_URL@@`, `@@CLEARANCE_OBSERVE_AWS_ENVIRONMENT@@`, `@@CLEARANCE_OBSERVE_AWS_ROLE_ARN@@`, `@@CLEARANCE_OBSERVE_AWS_TRAIL_ROLE_ARN@@` | `clearance.observeAWS.account`, `region`, `queueURL`, `environment`, `roleARN`, `trailRoleARN`, as JSON strings; `account`, `queueURL`, `roleARN` and `applyRoles` are checked when on |
| `@@CLEARANCE_OBSERVE_AWS_TRAIL_NAME@@` (default `organization`), `@@CLEARANCE_OBSERVE_AWS_TRAIL_BUCKET@@`, `@@CLEARANCE_OBSERVE_AWS_TRAIL_PREFIX@@`, `@@CLEARANCE_OBSERVE_AWS_TRAIL_REGION@@` (default `us-east-1`), `@@CLEARANCE_OBSERVE_AWS_TRAIL_REGIONS@@` (default `[us-east-1]`) | `clearance.observeAWS.trail.name`, `bucket`, `prefix`, `region`, `regions` |
| `@@CLEARANCE_OBSERVE_AWS_DATA_BUCKETS@@`, `@@CLEARANCE_OBSERVE_AWS_RULES@@` (default `[observe-aws-cloudtrail, observe-aws-config]`), `@@CLEARANCE_OBSERVE_AWS_APPLY_ROLES@@`, `@@CLEARANCE_OBSERVE_AWS_SSO_ADMIN_ROLES@@`, `@@CLEARANCE_OBSERVE_AWS_GOVERNED_ACCOUNTS@@` | `clearance.observeAWS.dataBuckets`, `rules`, `applyRoles`, `ssoAdminRoles`, `governedAccounts`, JSON lists |
| `@@CLEARANCE_TARGETS_SOURCE@@`, `@@CLEARANCE_TARGETS_URL@@`, `@@CLEARANCE_TARGETS_SCHEDULE@@` (default `3-59/15 * * * *`) | the target registry publisher (`59-clearance-targets`, only under `clearance.targets.enabled`): the source this cluster publishes under (its name), the core as it reaches it (`clearance.gate.url`, default the in-cluster core) and the cron schedule (`clearance.targets.schedule`) |
| `@@CLEARANCE_TARGETS_JSON@@`, `@@CLEARANCE_TARGETS_EGRESS@@` | the declared target set, derived (`docs/clearance-map.md`), as indented JSON; and the publisher's egress to the core, a YAML flow list |
| `@@CLEARANCE_ATTEST_TRUST_ROOT_JSON@@`, `@@CLEARANCE_ATTEST_IDENTITY@@`, `@@CLEARANCE_ATTEST_ISSUER@@`, `@@CLEARANCE_ATTEST_REKOR_PUBLIC_URL@@` | clearance-api's attestation verification trust (`api.attest.*`; only under `clearance.attestation.keyless` and `signing.trustedRoot`): `signing-pki/trusted-root.json` as a JSON string, the core's service-account identity (`https://kubernetes.io/namespaces/<clearance namespace>/serviceaccounts/clearance-core`), the issuer (`clearance.attestation.issuer`, default this cluster's `@@ISSUER@@`) and Rekor's public URL (`clearance.attestation.rekorPublicUrl`, default `<scheme>://rekor.<domain>` with the Glidepath control plane and gateway routes) |
| `@@CLEARANCE_WITNESS_NAME@@` | `clearance.witness.name`: the name the log's operator lists this witness under (an annotation on the namespace) - only under `#@if clearance.witness.enabled` (the directory) |
| `@@CLEARANCE_WITNESS_KEY_SECRET@@` | `clearance.witness.keySecret`, default `hangar-witness-<cluster name>-key`: the Infisical secret holding the witness's signing key (private) |
| `@@CLEARANCE_WITNESS_IMAGE_REPOSITORY@@`, `@@CLEARANCE_WITNESS_IMAGE_DIGEST@@` | `versions.clearance.witnessImage` (`clearance-witness` by digest; required with `clearance.witness.enabled`, and added exactly to Flight admission's allowed images) split at the `@`: the chart's `image.repository` and `image.digest` (the witness is installed from the published chart at `versions.clearance.chart`, 0.65.0 or later) |
| `@@CLEARANCE_WITNESS_HOST@@` | `clearance.witness.host`, default `witness.<domain>`: the route the log's core reaches (through its hostAlias) |
| `@@CLEARANCE_WITNESS_LOGS@@` | `clearance.witness.logsVkeys` (log verifier keys, type 0x01, checked): the witness's `--logs-file`, one per line, as a JSON string |
| `@@CLEARANCE_WITNESS_STORAGE_SIZE@@`, `@@CLEARANCE_WITNESS_STORAGE_CLASS@@` | `clearance.witness.storage.size` (default `64Mi`) and `storageClass` (line renders only when set): the witness's state claim |
| `@@VANTA_MOCK_IMAGE@@`, `@@CLEARANCE_GRC_IMAGE_DIGEST@@` | `<registry.host>/<registry.owner>/clearance-vanta-mock@<versions.clearance.vantaMockImageDigest>`; `versions.clearance.grcImageDigest` (the chart's `grc.image.digest`) - only under `clearance.vantaMock.enabled` |
| `@@VANTA_MOCK_CLIENT_ID@@`, `@@VANTA_MOCK_EVIDENCE_RESOURCE_ID@@`, `@@VANTA_MOCK_REPORT_RESOURCE_ID@@` | `clearance.vantaMock.clientId`, `evidenceResourceId`, `reportResourceId` as JSON strings (ids the double accepts and clearance-grc sends; not secrets) |
| `@@CLEARANCE_GRC_ENVS@@`, `@@CLEARANCE_GRC_LINK_BASE@@` | `clearance.vantaMock.envs` as a JSON list (the chart's `grc.envs`); `clearance.vantaMock.linkBase`, default `https://clearance.<domain>`, as a JSON string (the origin evidence items link back to) |
| `@@CLEARANCE_SLACK_PUBLIC_URL@@`, `@@CLEARANCE_SLACK_HOST@@` | `clearance.slack.publicUrl` (an https origin, checked) as a JSON string, and its host name: the link pages' URL (chart `slack.publicUrl`), the Dex client's redirect `https://<host>/link/idp`, the route, the Gateway listener and the certificate - only under `clearance.slack.enabled` |
| `@@CLEARANCE_SLACK_CLIENT_ID@@`, `@@CLEARANCE_SLACK_TRANSPORT@@` (default `socket`) | `clearance.slack.slackClientId` (the Slack app's Client ID, public) as a JSON string; `clearance.slack.transport` (`socket` or `events`) |
| `@@CLEARANCE_SLACK_CA_CONFIGMAP@@` | `clearance.slack.caConfigMap` (the chart's `slack.tls.caConfigMap`, default `hangar-cluster-ca` from `clearance_https_defaults`; read only under `#@if clearance.slack.caConfigMap`) |
| `@@CLEARANCE_SLACK_WEB_URL@@` | `clearance.slack.webUrl`, default `<gateway.scheme>://clearance.<domain>/changes/{id}` with `clearance.web.enabled`, else empty (tier 3 goes to the CLI), as a JSON string |
| `@@CLEARANCE_SLACK_ROUTES@@` | `clearance.slack.routes` (`groups`, `apps`, `scopes`, `default`, `security`, `ops`; channel ids) normalised, a JSON map: the chart's `slack.routes` |
| `@@CLEARANCE_SLACK_IMAGE_DIGEST@@` | `versions.clearance.slackImageDigest`: `clearance-slack` by digest (chart `slack.image.digest`) |
| `@@CLEARANCE_SLACK_IDP_PEERS@@`, `@@CLEARANCE_SLACK_IDP_PORT@@` | the pod's egress to the IdP's public issuer URL (discovery, token endpoint): `clearance.slack.idp.hostAlias` as one `/32`, else `idp.cidrs` (default `["0.0.0.0/0"]`), as `ipBlock` peers; port 443 with `gateway.scheme: https`, else 80 |
| `@@CLEARANCE_SLACK_HOST_ALIASES@@` | `clearance.slack.idp.hostAlias` as the chart's `slack.hostAliases` for `dex.<domain>` (`[]` when unset: the name resolves by DNS) |
| `@@CLEARANCE_SLACK_ACME_EMAIL@@`, `@@CLEARANCE_SLACK_ACME_SERVER@@` | `clearance.slack.tls.dns01.email` (required) and `.server` (default Let's Encrypt production) - only under `tls.mode: dns01-route53` |
| `@@CLEARANCE_SLACK_DNS01_ZONE_ID@@`, `@@CLEARANCE_SLACK_DNS01_REGION@@` (default `us-east-1`), `@@CLEARANCE_SLACK_DNS01_ROLE_ARN@@` | `clearance.slack.tls.dns01.hostedZoneID`, `region`, `roleARN` (the role is only used with `auth: serviceAccount`, the default) |
| `@@CLEARANCE_TLS_PLAIN_HTTP@@` | `clearance.tls.plainHttp` (default true): the chart's `tls.plainHttp`, whether the 8080 listener stays beside 8443. Only under `#@if clearance.tls.enabled` |
| `@@CLEARANCE_TLS_ISSUER_REF@@` | the chart's `tls.certManager.issuerRef`: ClusterIssuer `hangar-cluster-ca` with `components.clusterCA`, else an empty name (the chart's own namespaced CA). Only under `#@if clearance.tls.enabled` |
| `@@CLEARANCE_TLS_ISSUER_DESC@@` | the same issuer in words, for the comment beside it |
| `@@CLEARANCE_BACKEND_PORT@@` | the port the Gateway's routes send to on `clearance-core` and `clearance-api` (`routes.yaml`, `github-app.yaml`): `8443` with `clearance.tls.enabled` and `clearance.tls.gatewayBackendTLS` (the Gateway re-encrypts, `backend-tls.yaml`), else `8080` as before |
| `@@CLUSTER_CA_TRUSTED_SOURCES@@` | `clusterCA.trustedCAs` (SEC-7): one `inLine` Bundle source per PEM, pre-indented, in `10-crds-operators/cluster-ca/ca.yaml`. Only under `#@if clusterCA.trustedCAs`; empty otherwise |
| `@@CLEARANCE_CORE_STARTUP_SECONDS@@` | `clearance.core.startupSeconds` (whole seconds, 1 to 3600; unset is the chart default 300): how long the core may take to start, since it verifies the whole chain from genesis before it listens (chart `core.startupSeconds`). Rendered only under `#@if clearance.core.startupSeconds`, so a cluster that does not set it renders byte for byte as before |
| `@@CLEARANCE_CORE_RESOURCES@@` | `clearance.core.resources` (`requests` and `limits`, each `cpu` and `memory`, Kubernetes quantities): only the keys it sets, as one nested flow mapping that Helm merges over the chart's `core.resources`. Only under `#@if clearance.core.resources` |
| `@@CLEARANCE_CORE_METRICS_LISTEN@@` | `clearance.core.metricsListen` (`host:port`), the core's opt-in `/metrics` listener (chart `core.metricsListen`, clearance 0.65.0), JSON-quoted. Only under `#@if clearance.core.metricsListen`: unset renders nothing |
| `@@CLEARANCE_CORE_METRICS_FROM@@` | `clearance.core.metricsFrom` (NetworkPolicy peers) as a JSON flow list; unset, Apron's own Prometheus (`observability` namespace, pods `app.kubernetes.io/name: prometheus`) when `components.observability` is on, else `[]`. The chart's `networkPolicy.core.metricsFrom`; only under `#@if clearance.core.metricsListen` |
| `@@CLEARANCE_CORE_ALERTS@@` | `clearance.core.alerts` (`enabled`, `labels`, `verifiedStaleAfter`): only the keys it sets, as one flow mapping for the chart's `core.alerts` (clearance 0.65.0), which Helm merges over its defaults; with `enabled: true`, no `labels` and `components.observability` on, `labels` defaults to `{"release": "kube-prometheus-stack"}`. Only under `#@if clearance.core.alerts`; `apron check` refuses alerts without `metricsListen` or without anyone allowed to scrape |
| `@@CLEARANCE_API_COVERAGE_CACHE_SECONDS@@` | `clearance.api.coverageCacheSeconds` (default 0, 0 to 300): how long clearance-api reuses a coverage answer (chart `api.coverageCacheSeconds`, `CLEARANCE_API_COVERAGE_CACHE_SECONDS`, Clearance 0.51.0+). Rendered only under `#@if clearance.api.coverageCacheSeconds`, so a cluster that does not set it renders byte for byte as before |
| `@@CLEARANCE_GITHUB_APP_ID@@` | `clearance.githubAppId`, the Clearance GitHub App's id (public; optional, used with `clearance.githubApp`) |

## Generated per cluster (cluster.yaml `generated:`)

`apron init` (hack/new_cluster.py) generates these with 20 random bytes (hex), like `openssl rand -hex 20`. They
protect ClusterIP-only databases and are committed in the cluster repo by design. Never copy them between clusters.

| Token | Value from |
|---|---|
| `@@INFISICAL_PG_PASSWORD@@`, `@@INFISICAL_REDIS_PASSWORD@@` | `generated.infisicalPgPassword` / `infisicalRedisPassword` (Infisical host) |
| `@@REKOR_MYSQL_PASSWORD@@`, `@@REKOR_MYSQL_ROOT_PASSWORD@@` | `generated.rekorMysqlPassword` / `rekorMysqlRootPassword` (Glidepath) |

## Signing PKI (C-2a, off by default)

| Token | Value from |
|---|---|
| `@@SIGNING_FULCIO_CHAIN@@` | `signing-pki/fulcio-chain.pem` in the cluster repo (the new Fulcio chain, intermediate then root, public), as a JSON string; read only with `signing.managedKeys` |
| `@@SIGNING_TRUSTED_ROOT@@` | `signing-pki/trusted-root.json` (the Sigstore TrustedRoot, public), as a JSON string; read only with `signing.trustedRoot` |
| `@@CLEARANCE_FULCIO_URL@@` | `clearance.attestation.fulcioUrl`, default `http://fulcio-server.fulcio-system.svc` |
| `@@CLEARANCE_REKOR_URL@@` | `clearance.attestation.rekorUrl`, default `http://rekor-server.rekor-system.svc` |
| `@@CLEARANCE_ATTEST_AUDIENCE@@` | `clearance.attestation.audience`, default `sigstore` (the client-id in Fulcio's issuer entry) |
