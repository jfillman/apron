# Release notes: default changes

Apron has no tags; each entry is a change to what a render does when `cluster.yaml` says nothing. A key set in `cluster.yaml`
always wins over a default, and every default below has the value that restores the old behaviour.

## Tenant certificate names are checked (warn)

With `components.policy` and `components.certManager`, Apron renders a new Application, `cert-names`: admission policies for what a
tenant namespace (`app-*`, `infra-*`) may ask cert-manager for. The default warns and audits; nothing is refused.
`admission.certificateNames: deny` refuses, `off` renders nothing. See [cert-manager](cert-manager.md#tenant-certificate-names-admissioncertificatenames).

## HolmesGPT is removed

Apron no longer renders HolmesGPT. The `70-ai-triage/` directory, the `components.aiTriage` switch and the `aiTriage.*` sizing
keys are gone. A `cluster.yaml` that still sets them renders as before: the keys are ignored, without a warning, so delete them
when convenient. The next render removes `70-ai-triage/` from the cluster repo.

**A cluster that had it keeps leftovers to delete by hand.** The root Application does not prune, so the Argo CD Applications
`holmesgpt` and `holmesgpt-creds` stay if they exist. Delete them first: while `holmesgpt` exists it can put its objects back.
Then delete the namespace, the cluster-scoped RBAC and the CRDs (deleting a CRD deletes every object of that kind):

```
kubectl -n argocd delete application holmesgpt holmesgpt-creds --ignore-not-found
kubectl delete namespace holmesgpt --ignore-not-found
kubectl delete clusterrole holmesgpt-holmes-cluster-role --ignore-not-found
kubectl delete clusterrolebinding holmesgpt-holmes-cluster-role-binding --ignore-not-found
kubectl delete crd healthchecks.holmesgpt.dev scheduledhealthchecks.holmesgpt.dev triggeredhealthchecks.holmesgpt.dev --ignore-not-found
```

The secrets `anthropic-api-key` and `github-mcp-token` in the cluster's secret store were read for HolmesGPT. Apron renders
nothing that reads them now; remove or revoke them if nothing else of yours does.

## Grafana's admin password is generated in the cluster

The render no longer holds a password for Grafana's `admin` user. External Secrets makes one in the cluster, once, in the Secret
`observability/grafana-admin`, through a new Application `grafana-admin`. **The old login stops working with the first sync of this
render.** Read the new password with:

```
kubectl -n observability get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
```

Grafana's pod is replaced. Until the Secret exists the new pod waits (`CreateContainerConfigError`) and the old one keeps serving.

**Delete the old Secret.** The chart's own Secret, `kube-prometheus-stack-grafana`, is no longer rendered, and nothing reads it once the
new pod runs. The Application does not prune, so it shows OutOfSync until you delete that Secret, and `ArgoCDAutomatedAppOutOfSync`
fires after two hours. Wait until Grafana's new pod is ready, then delete it. The new Secret is `grafana-admin`: keep that one.

```
kubectl -n observability rollout status deployment/kube-prometheus-stack-grafana
kubectl -n observability delete secret kube-prometheus-stack-grafana
```

**Changing the password.** Later syncs keep it. To get a new one, delete the Secret, wait until External Secrets has made it again, and
restart Grafana. Until the restart the running pod keeps the old password.

```
kubectl -n observability delete secret grafana-admin
kubectl -n observability get secret grafana-admin      # repeat until it is there again
kubectl -n observability rollout restart deployment/kube-prometheus-stack-grafana
```

**New check.** `observability.full: true` now needs `components.externalSecrets: true`, and `apron check` refuses a `cluster.yaml` without
it. Every profile has it on. If yours sets it to `false`, set it to `true`, or set `observability.full: false`, which also removes
Grafana, Loki, Thanos and MinIO.

## Grafana 13.1.13 (security)

Grafana moves from 13.1.1 to 13.1.13, the same minor, for CVE-2026-142621 (critical) and the other security fixes in between.
CVE-2026-142621 lets a user with the Viewer role crash the server, and possibly run code, through SQL expressions. The next render
sets the image, pinned by digest, in `40-observability/kube-prometheus-stack/application.yaml`; the chart stays at 87.19.1. Only a
cluster with `observability.full` has Grafana.

The Application syncs by itself. Grafana's pod is replaced, and Grafana's objects get the new version in their
`app.kubernetes.io/version` label. Grafana keeps its database in the pod: dashboards, users and settings made by hand in the
Grafana UI are gone afterwards, as whenever the pod is replaced. Provisioned data sources and dashboards come back.

## Traefik v3.7.23 (security)

Traefik moves from v3.7.6 to v3.7.23, the same minor, for the security advisories fixed in between, among them GHSA-f52w-8j3h-j724.
The next render changes the image in `10-crds-operators/traefik/traefik.yaml`. Arguments, RBAC and the Gateway API CRDs (v1.5.1,
which v3.7 still supports) stay as they are.

What behaves differently for routes on the Gateway:

- An HTTPRoute backend on Service port 443, or on a port named `https*`, is now reached over plain HTTP, unless the port has
  `appProtocol: https` or a `BackendTLSPolicy` names the Service. The routes Apron renders to an https backend have the policy.
- When two routes match a request equally well, the older one always serves it. Before, it could be either.
- `CONNECT` requests get 501. A request with more than 500 header values gets 431. `Upgrade: h2c` is no longer forwarded.
- Router and service names in metrics and access logs change.

## Crossplane v2.3.8 (security)

The Crossplane chart moves from 2.3.4 to 2.3.8, the same minor. It fixes GHSA-cpg7-487r-vw33 (high) and GHSA-j9mf-2932-xm3f (critical),
both in the RBAC manager. The next render changes the chart version only; the `crossplane` Application syncs by hand
(`hangar.io/sync-manual-reason`), and its two Deployments restart.

What can refuse something that worked before: a namespaced composite can no longer compose a cluster-scoped resource. The RBAC
manager binds a provider's rights only to a Deployment in the namespace Crossplane runs its packages in, and builds the generated
roles only from CRDs that exist and that the provider or XRD owns. Apron runs every provider in `crossplane-system`.

## Kyverno v1.19.2 (security)

The Kyverno chart moves from 3.9.0 (v1.19.0) to 3.9.2 (v1.19.2), the same minor. v1.19.2 fixes 24 advisories, 9 of them critical,
among them GHSA-3xfv-vq8x-qhg4, GHSA-4pqm-wqq6-h9q2 and GHSA-h3pm-q9ww-f439. The next render changes one line per cluster, the chart
version. On the cluster that is new images for every Kyverno pod, its hook Jobs included, and deprecation warnings on the CRDs of the old `kyverno.io`
policy kinds. No object is added or removed, and Apron's own policies use the new `policies.kyverno.io` kinds.

What can refuse something that worked before: a namespaced policy that reaches outside its namespace or uses a global context entry,
and a policy whose CEL costs too much to evaluate. Image checks no longer trust the result of the mutating webhook, so
the validating webhook verifies the image itself.

## Argo CD v3.5.13 on both instances (security)

Both Argo CD instances move from v3.5.0 to v3.5.13, the same minor. It fixes GHSA-43vj-mr2c-f2gw and GHSA-32j2-vqvw-hj3m
(both critical, repo-server), and the advisories fixed on the way in v3.5.4 and v3.5.9. The next render shows, on every cluster:

- `01-argocd-platform/install.yaml`: the `argocd` image, dex v2.45.1, and Bitbucket's new SSH host keys. No CRD, RBAC rule or
  setting changes. The first instance does not manage itself, so apply this file by hand, as for every change to it.
- `01-argocd-platform/argocd-apps-install/application.yaml`: `global.image.tag`, from the new `versions.argocdImageTag`. The chart
  stays at 10.3.2: no chart release carries a 3.5 patch after v3.5.7.

What can refuse something that worked before: a Helm release name (or the Application name, where none is set) that is not
lowercase letters, digits, `-` and `.` or is longer than 53 characters; an OCI manifest over 4 MiB; `helmGlobals.configHome` in
a kustomization; a git source that is a bare repository inside another one.

| Default now | Restore the old behaviour with |
|---|---|
| `versions.argocdImageTag: v3.5.13` | not recommended; `versions.argocdImageTag` moves the second instance only |

## Clearance's four renamed keys are accepted under both prefixes (CLR-1)

Clearance 0.76.0 moves its remaining keys from `clearance.hangar.io` to the product domain, `clearancehq.dev`, in the domain's three
migration steps (clearance `docs/product-domain.md`; 0.77.0 and 0.78.0 change none of these keys). Apron used four of them under the
legacy prefix only, so step 3 would have broken it. A render now has both prefixes, whatever `clearance.productDomain` says. No
migration step is set, no legacy key is removed, and no pod template changes. The next render shows:

- **Every cluster**, `01-argocd-platform/install.yaml` (ConfigMap `argocd-cm`): `observe-k8s.clearancehq.dev/beat` beside
  `observe-k8s.clearance.hangar.io/beat` in `ignoreResourceUpdates` for ConfigMaps and for Secrets.
- **The core and the gate on one cluster** (`components.clearance` and `clearance.gate.enabled`),
  `55-clearance/clearance/application.yaml`: one more peer in the core's NetworkPolicy, pods labelled `clearancehq.dev/injected: wait`
  in any namespace. The peer for `clearance.hangar.io/injected: wait` stays.
- **`clearance.gate.agent.gatedSet: true`**, `02-argocd-apps/tenant-onboarding/chart/applicationset.tmpl.yaml`:
  `tenant-onboarding-gated` also preserves `clearancehq.dev/switched`, and every Application it generates gains the annotation
  `clearancehq.dev/protect: "true"`. To opt such an Application out by hand, first stop the set from generating it, because the set
  puts both `protect` annotations back; then remove both (README, the hand-over back to `tenant-onboarding` and the gate's removal).

Render and sync this on a cluster before moving it to step 3.

| Default now | Restore the old behaviour with |
|---|---|
| both prefixes for `beat`, `protect`, `switched` and `injected=wait` | no `cluster.yaml` key; on the legacy names the added keys match nothing |

## https for every platform host on the Gateway (`gateway.platformHTTPS`, SEC-13)

A new key, off when unset: no default changes and the render stays the same. `gateway: {platformHTTPS: true}` adds one https listener
on 443 for `*.<domain>` to the Gateway, with a certificate from the cluster CA, on a cluster with Clearance or without. The http listener
stays and nothing redirects. It needs `components.clusterCA` and `components.gatewayRoutes`, and `apron check` refuses it with
`traefik.loadBalancer.certificateArn` (README, "The cluster CA").

| Default now | Restore the old behaviour with |
|---|---|
| unchanged: `gateway.platformHTTPS` is off | nothing to restore; after turning it on, remove the key |

## glidepath-api reads people-dex's keys over https (SEC-2 follow-up)

With `autopilot.people`, `components.gatewayRoutes`, `autopilot.peopleTls`, `autopilot.peopleTlsClusterCA` **and a Glidepath that has glidepath#382**
(`versions.glidepath: main`; the default pin `v0.1.0` predates it, and no release tag has it yet), glidepath-api's
`api.oidc.jwksUrl` is `https://people-dex.autopilot-system.svc:5557/dex/keys` and `api.oidc.jwksCAConfigMap` is `hangar-cluster-ca`
(the trust-manager ConfigMap that exists in every namespace; glidepath#382 reads its `ca.crt` as `OIDC_JWKS_CA_FILE`). With `peopleTls`
alone the CA is only in Secret `people-dex-tls` in `autopilot-system`, which glidepath-api cannot mount, so it keeps the http URL.
Nothing changes without `peopleTls`, and nothing changes on the default pin: an older chart ignores `jwksCAConfigMap`, so Apron keeps the http URL
there. The rule is one derived flag, `glidepath.oidcJwksCA` (`glidepath_oidc_jwks_ca` in `hack/apronlib.py`; `GLIDEPATH_OIDC_JWKS_CA_MIN` takes the
first tag that has the chart value). `apron check` is unchanged: glidepath-api has no plain-http switch to count.

| Default now | Restore the old behaviour with |
|---|---|
| glidepath-api's key URL is https with the cluster CA under `peopleTls` + `peopleTlsClusterCA`, with `versions: {glidepath: main}` | no key of its own: pin `versions.glidepath` to a tag without #382, or turn `autopilot.peopleTlsClusterCA` off (which also moves people-dex back to its own CA) |

## clearance-slack trusts the cluster CA (SEC-3a step 7 prep)

With `clearance.slack.enabled`, `clearance.tls.enabled` and `versions.clearance.chart` 0.68.0 or later, `clearance.slack.caConfigMap`
defaults to `hangar-cluster-ca` and the Clearance Application passes it as the chart's `slack.tls.caConfigMap` (mounted at
`/etc/clearance-ca`, read as `CLEARANCE_CA_FILE`). While `clearance.tls.plainHttp` is true clearance-slack's URLs stay http, so the CA is
mounted and unused. `apron check` no longer counts clearance-slack as a plain-http caller of `clearance.tls.plainHttp: false` once the
key is set, and refuses the key on a chart older than 0.68.0.

| Default now | Restore the old behaviour with |
|---|---|
| `clearance.slack.caConfigMap: hangar-cluster-ca` | `clearance.slack.caConfigMap: ""` |

## Clearance 0.75.0: `clearance.productDomain` is required

`clearance.gate.domainStep` is no longer read: no migration step is passed to any chart or to the plugin. `apron check` refuses
an unset `clearance.productDomain` wherever Clearance runs; an existing install sets `clearance.hangar.io`.

## The Autopilot gateway is the Go one

With `components.autopilot`, `autopilot.gateway.implementation` unset now means `go`; it meant `python`. Apron pins the Go image
(`versions.autopilot.gatewayGo`) and renders its migrate Job. `python` stays selectable for one more release.

What to do before the next render of a cluster with `components.autopilot`:

- **It already says `implementation: go`:** nothing has to change. Unless `go.migrateJob` is set to `false`, the render gains the
  migrate Job and its NetworkPolicy; the Job finds its indexes in place and changes nothing. `go.tag` and `go.digest` can be
  deleted to follow Apron's pin.
- **It runs the Python gateway:** set `implementation: python` to change nothing now. To move, follow the ordered cutover in
  autopilot's `docs/admin/go-gateway-release.md` (README, "The Autopilot gateway", has the settings).
- **It is new:** add the settings `apron check` names.

`apron check` refuses a render that would switch to Go while one of the cluster's own settings is missing. A cluster that runs Python and
already has all of them prepared would switch on its next render, so set `implementation: python` there before you render.

| Default now | Restore the old behaviour with |
| --- | --- |
| `autopilot.gateway.implementation: go` | `autopilot.gateway.implementation: python` |
| `autopilot.gateway.go.migrateJob: true` with `go` | `autopilot.gateway.go.migrateJob: false` |

## The observer's Crossplane rule covers SLO and PostgreSQL

`57-clearance-observe` (clearance.observe.enabled) now names all three of Airframe's composites in an app's namespace as
`rules.crossplaneCompositeKinds` (RolloutWatch, SLO, PostgreSQL), and what their compositions create as
`rules.crossplaneComposedKinds` (ServiceAccount, PrometheusServiceLevel, ConfigMap, Cluster, NetworkPolicy). Before, only
RolloutWatch and the chart's composed default (ServiceAccount) were named, so Crossplane's writes to an SLO, a PostgreSQL
and the objects composed from them were recorded as out-of-band changes. The rule set's version is now 2026.12.14.

| Default now | Restore the old behaviour with |
| --- | --- |
| composites RolloutWatch, SLO, PostgreSQL; composed ServiceAccount, PrometheusServiceLevel, ConfigMap, Cluster, NetworkPolicy | no `cluster.yaml` key: edit the template |

## The gated set sets `clearance.hangar.io/parent-source` (Clearance CF-19)

With `clearance.gate.agent.gatedSet: true`, `tenant-onboarding-gated` now writes the annotation
`clearance.hangar.io/parent-source` on every Application it generates: the sources the template gives that environment, as
JSON (Clearance v0.69.1 `docs/gate.md`, "A switched Application follows its parent"). The agent follows it for an
Application it has switched, so a new default chart revision or a new `chart` in identity.yaml now reaches a switched
Application; before, the Application kept the sources it had when it was switched. The set's `spec.sources` and the
annotation are written from one value in its templatePatch; tenant-onboarding is unchanged, and a cluster without
`gatedSet` renders byte for byte as before.

On the first render with this change, every switched Application whose stored sources differ from what the template gives
it now (for example a chart revision bumped since the switch) is followed: the agent writes the new sources into its plugin
source, and the plugin registers the new render, which needs a clearance like any change. An Application whose parent has
not changed since its switch sees no write.

| Default now | Restore the old behaviour with |
| --- | --- |
| the gated set writes `clearance.hangar.io/parent-source` | no `cluster.yaml` key: it comes with `clearance.gate.agent.gatedSet` (needs the agent at Clearance v0.69.1 or later to have an effect; an older agent ignores the annotation) |

## Glidepath pinned to its first release, v0.1.0

`versions.glidepath` was `main`: every Glidepath Application (the control plane, the catalog and the Rekor values) followed
Glidepath's main branch, so a sync picked up whatever had merged there. It is now `v0.1.0`, Glidepath's first release tag, so
a render installs a fixed revision and a newer Glidepath arrives only with a bump here. The tag fixes Glidepath's code, charts
and values; its images are referenced by tag, not digest (Glidepath's CHANGELOG, v0.1.0). `versions.glidepathRunTasks` is
unchanged and matches v0.1.0's values (the render check passes against the tag).

| Default now | Restore the old behaviour with |
| --- | --- |
| `versions.glidepath: v0.1.0` | `versions: {glidepath: main}` in `cluster.yaml` |

## Clearance over https by default (SEC-3c, A-26)

The defaults live in one place, `clearance_https_defaults` in `hack/apronlib.py`, which `apron render` and `apron check` both
read (through `derive`). They apply only with `components.clearance` and `components.certManager` on (the prod and platform
profiles have `clearance: false`, so they are unchanged), and the https ones only when the cluster CA is on and every Clearance
chart the cluster runs has the https values (`versions.clearance.chart` 0.54.0+; the agent chart 0.54.0+ with the gate's agent;
the observe charts 0.66.0+ when they are on). Otherwise the cluster renders as before.

| Default now | Restore the old behaviour with |
|---|---|
| `components.trustManager: true`, `components.clusterCA: true` (with Clearance and cert-manager on) | `components.clusterCA: false`, then `components.trustManager: false` (this also keeps every https default below off) |
| `clearance.tls.enabled: true` (the core and API also serve https on 8443; 8080 stays, `clearance.tls.plainHttp` is still true) | `clearance.tls.enabled: false` |
| `clearance.gate.url: https://clearance-core.<namespace>.svc:8443` (plugin, wait Job and its admission pin, agent and audit-collector core URL, targets publisher and its egress) | `clearance.gate.url: http://clearance-core.<namespace>.svc:8080` |
| `clearance.gate.caConfigMap: hangar-cluster-ca` (when the gate or the targets publisher is on and a URL is in-cluster https) | `clearance.gate.url` on http (then `clearance.gate.caConfigMap: ""` if the plugin should not mount the CA) |
| `clearance.gate.waitCAConfigMap: hangar-cluster-ca` and `clearance.gate.waitCAInject: true` (with the gate; no unfinished wait Job may exist when it first rolls out) | `clearance.gate.waitCAInject: false`, `clearance.gate.waitCAConfigMap: ""` |
| `clearance.observe.caConfigMap: hangar-cluster-ca` (audit collector, when its core URL is in-cluster https) | `clearance.observe.coreURL` and `clearance.gate.url` on http (8080); then `clearance.observe.caConfigMap: ""` if the collector should not mount the CA |
| `clearance.observeAWS.apiURL: https://clearance-api.<namespace>.svc:8443` and `caConfigMap: hangar-cluster-ca` (AWS collector) | `clearance.observeAWS.apiURL` and `coreURL` on http (8080); then `clearance.observeAWS.caConfigMap: ""` if the collector should not mount the CA |

The Autopilot gateway and read API and the Glidepath catalog were not defaulted by SEC-3c (neither product could trust a private CA for its Clearance URL); SEC-11 below completes them.
`clearance.tls.plainHttp` stays true, so 8080 keeps answering.

`apron check` no longer demands `autopilot.gateway.go.plainHttp.clearanceApi` once `autopilot.gateway.clearanceApiURL` is https.

An explicit empty string (`caConfigMap: ""`) is a value and wins over a default; a key that is absent or null takes the default.

## Autopilot and Glidepath over https by default (SEC-11, A-26 a / A-28 a)

A public default change, in the same `clearance_https_defaults`, under the same conditions as SEC-3c (Clearance, cert-manager, trust-manager and
the cluster CA on, `clearance.tls.enabled` true, charts new enough; `clearance.gate.hostAlias` unset). It needs the Autopilot gateway that
carries `CLEARANCE_CA_FILE` (SEC-9, autopilot#134), which this change pins, and the Glidepath catalog that carries
`agentGates.clearanceCAConfigMap` (SEC-10, glidepath#327, on glidepath main: `versions.glidepath` is `main` and the catalog Application tracks it,
so a sync picks it up). A cluster whose `autopilot.gateway.go.tag` is older than `gateway-go-v0.7.0` must set it first (or restore http below).
`hack/check.py` enforces this floor: a Go gateway (`implementation: go`) tagged older than `gateway-go-v0.7.0` is refused while its Clearance URL (core or api) is https, with the message naming the minimum and how to restore http.

| Default now | Restore the old behaviour with |
|---|---|
| `versions.autopilot.gateway` and the Python gateway and read API image `gateway-v0.11.0` (was `gateway-v0.10.0`; the Hangar policy bundle is unchanged) | none needed; pin it back only by editing the template |
| `autopilot.gateway.clearanceCoreURL: https://clearance-core.<namespace>.svc:8443` (gateway) | `autopilot.gateway.clearanceCoreURL: http://clearance-core.<namespace>.svc:8080` |
| `autopilot.gateway.clearanceApiURL: https://clearance-api.<namespace>.svc:8443` (gateway and read API; the Go gateway no longer gets `CLEARANCE_API_ALLOW_HTTP`) | `autopilot.gateway.clearanceApiURL: http://clearance-api.<namespace>.svc:8080` (then `autopilot.gateway.go.plainHttp.clearanceApi: true` with the Go gateway) |
| `autopilot.gateway.clearanceCAConfigMap: hangar-cluster-ca`, mounted at `/etc/clearance-ca` and named by `CLEARANCE_CA_FILE` (was `SSL_CERT_FILE`, opt-in) | `autopilot.gateway.clearanceCAConfigMap: ""` (with both URLs on http) |
| `glidepath.clearanceUrl: https://clearance-core.<namespace>.svc:8443`, the catalog's `agentGates.clearanceUrl` (new key; was fixed http 8080) | `glidepath.clearanceUrl: http://clearance-core.<namespace>.svc.cluster.local:8080` |
| `glidepath.clearanceCAConfigMap: hangar-cluster-ca`, the catalog's `agentGates.clearanceCAConfigMap` (new key; the Bundle's ConfigMap exists in every namespace, so each app's `-cicd` namespace has it) | `glidepath.clearanceCAConfigMap: ""` |

`autopilot.gateway.clearanceCoreURL`, `clearanceApiURL` and `clearanceCAConfigMap` stay as overrides. Restoring everything:
`clearance.tls.enabled: false` or `components.clusterCA: false` turns every default in this file and the SEC-3c table off at once. A default
render with Clearance on has no `http://` Clearance URL (`tests/cases/73-clearance-https-default.sh` asserts it). `apron check` now also
refuses `glidepath.clearanceUrl` on in-cluster https without `glidepath.clearanceCAConfigMap`, and `clearance.tls.plainHttp: false` while
`glidepath.clearanceUrl` is plain http. The vendored `tests/fixtures/autopilot-envtable.json` is the table at autopilot 2f7e2e1, with one local
`deployed` mark for `CLEARANCE_CA_FILE`.
