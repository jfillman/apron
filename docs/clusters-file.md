# The fleet's `clusters.yaml`

One record per cluster, at the root of the fleet's hub cluster repo (the cluster with the `control-plane` role;
its repo), next to `cluster-defaults.yaml`. Every product that needs to know about clusters reads it,
so a cluster is declared once ([Glidepath ADR-0024](https://github.com/<owner>/glidepath/blob/main/docs/admin/adr/0024-cluster-taxonomy-zone-roles-tier.md)).

| Reader | How | What it reads |
|---|---|---|
| Glidepath control plane | value file of `50-glidepath/glidepath-control-plane`; Apron also renders `policyValidation.clusters` from it | shared fields, `glidepath:`, `tenantsRepo` |
| Airframe cluster registry | value file of `00-bootstrap/cluster-registry` (Airframe `charts/cluster-registry`), rendering one `crossplane-system` ConfigMap per name and alias | shared fields, `airframe:` |

Each reader ignores keys it does not know, so a fleet running only Glidepath, or only Airframe, writes only the
shared fields and its product's section. Neither product reads the other's objects.

```yaml
scm: { owner: <owner> }                  # required: Airframe copies it into every record as scmOwner; host: optional, default github.com
clusters:
  - name: hangar-dev                     # the cluster's identity, used everywhere (secrets projects, XRs, Tower)
    zone: lower                          # lower | upper
    roles: [control-plane, workloads]    # control-plane | workloads | platform-services
    tenantsRepo: gitops-cluster-hangar-dev-tenants
    serviceAccountIssuer: https://hangarplatform.dev/oidc/hangar-dev
    airframe: { cicdReady: false, infisicalHost: true }
  - name: hangar-prod
    zone: upper
    roles: [workloads, platform-services]
    tenantsRepo: gitops-cluster-hangar-prod-tenants
    serviceAccountIssuer: https://hangarplatform.dev/oidc/hangar-prod
    airframe: { crossplaneReady: false }
    glidepath: { relaySecretName: cluster-hangar-prod-relay-token }
```

## Shared fields

- **`name`**: the cluster's identity. Choose one that will outlive the tool running the cluster: the name keys its
  Infisical projects, ClusterSecretStores and every
  Bootstrap XR's `devCluster`.
- **`zone`**: `upper` means nothing below it holds a write credential to it, and changes reach it only through a
  reviewed merge its own Argo CD syncs. `lower` clusters may be written to by pipelines. The control-plane cluster
  is always `lower`.
- **`roles`**: `control-plane` (the fleet's one CI/CD control plane and Bootstrap-tier Crossplane; exactly one
  cluster), `workloads` (application environments), `platform-services` (Backstage, observability).
- **`tenantsRepo`**: the cluster's tenants repo (where its tenant-onboarding ApplicationSet reads
  `tenants/<app>/<env>/identity.yaml`): a repository name under `https://<fleet scm.host>/<fleet scm.owner>/`, or a full `https://`
  URL. The fleet's `scm.host` is optional (default `github.com`) and is never either cluster's own host, so a bare name means the
  same repository to the writer and the control plane. `apron fleet add` writes it from the cluster's `cluster.yaml` (the same
  value its own render uses for `tenantsRepoURL`): the bare name only when the repository is under the fleet's host and owner, the
  full URL otherwise (another owner, or a cluster whose repos are on another host). Required on every record
  except the control plane's, and `apron check --fleet` refuses a value of any other shape on every record; see "Glidepath control
  plane" below.
- **`aliases`**: other names the cluster answers to. Each gets its own registry ConfigMap (annotated
  `hangar.io/alias-of`).
- **`serviceAccountIssuer`**: the cluster's public ServiceAccount token issuer, set with `components.clusterIdentity`
  ([cluster-identity.md](cluster-identity.md)), for example `https://hangarplatform.dev/oidc/<name>`. It must be
  an https URL. Rendered into the record as `serviceAccountIssuer`; cloud deploy roles that trust the cluster's
  tokens are built from it. Leave it out for a cluster still on the Kubernetes default issuer.
- **`apiServer`** and **`caData`** (optional, together or alone): the cluster's Kubernetes API server URL and the CA that
  signs it, so a reader such as Tower finds the cluster from the registry alone. `apiServer` must be an `https://` URL
  with a host and no user, password, query or fragment; `caData` is the base64 of the PEM CA certificate (the
  `certificate-authority-data` of a kubeconfig, or `terraform output -raw ca_data`). Both are public values: a record never
  carries a token, key or password, and `apron check` and Airframe's chart refuse a `caData` that is not a certificate.
  Rendered into the record unchanged; a record without them renders exactly as it did before. `apron fleet add` fills
  them: from `--api-server` / `--ca-data`, else `runtime.eks.apiServer` / `runtime.eks.caData` in the cluster's
  `cluster.yaml` (eks), else the cluster's kubeconfig context (kiac, kind, existing). Needs `versions.airframe.clusterRegistry`
  at the Airframe release that renders them.

## Fleet services

Facts about a service the whole fleet shares go at the top level of the file, next to `clusters:`, stated once.

- **`infisical:`** the fleet's one Infisical server: `orgId` (the organization every app's project lives in), `url`
  (how a cluster that does not host it reaches its API) and `inClusterUrl` (how the cluster with
  `airframe.infisicalHost` reaches it). Airframe's cluster-registry chart renders them into every record as
  `infisicalUrl` (`inClusterUrl` on the host, `url` elsewhere) and `infisicalOrgId`, and the SecretStore Composition
  reads those instead of hard-coding them (airframe review C9). All three are required once the block is present.
  Moving Infisical, or putting it behind TLS, is an edit here; every cluster that composes SecretStores runs the
  cluster-registry chart from this file so its own record is there to read.
- **`aws:`** the AWS account cloud targets live in: `accountId` (quoted; a bare 12-digit number renders as a float
  and the chart refuses it) and `permissionsBoundaryPolicy` (a customer managed policy's name in that account).
  Rendered into every record as `awsAccountId` and `awsPermissionsBoundaryArn`. Airframe's AwsLambdaTarget and
  AwsEcsTarget put that boundary on every IAM role they create, and the Crossplane identity's policy refuses any
  other (Airframe `docs/admin/cloud-credentials.md`). Both fields are required once the block is present.

## Product sections

- **`airframe:`** readiness flags, attested by a person after verifying the cluster live (not probed):
  `cicdReady` (the control plane runs here), `crossplaneReady` (Crossplane can compose onto it), `infisicalHost`
  (it runs the fleet's Infisical server), `autopilotReady` (Autopilot agent runs may go here; set only after
  autopilot's `tools/netpol_canary.py` passes on the cluster, and refused by the chart on a cluster without the
  control-plane role). The Composition gates read them with `type`, which the chart derives
  from `roles` (`control-plane` -> `dev`, else `upper`).
- **`glidepath:`** `relaySecretName`, required on every record except the control plane's own: the Secret holding
  the token that cluster's notifications present to the release relay.

### Glidepath control plane: each cluster's tenants repository

The control plane's `50-glidepath/glidepath-control-plane/values.yaml` carries `policyValidation.clusters.<cluster>.tenantsRepoURL`
for every record other than its own, rendered from each record's `tenantsRepo`:

```yaml
policyValidation:
  clusters: {"hangar-prod": {"tenantsRepoURL": "https://github.com/<owner>/gitops-hangar-prod-tenants.git"}}
```

The Glidepath broker's `/policy-bundle` (glidepath#321) returns each environment's `identity.yaml` from that repository, so the
Clearance gate renders the same tree the destination cluster's Argo CD deploys. Glidepath derives no default: without an entry the
gate for any cluster but the control plane's fails closed. So a non-control-plane record with no `tenantsRepo` (or one that is
neither a repository name nor an https URL) fails `apron render` of the control plane, naming the record, and `apron check --fleet`
refuses it too. The control plane's own tenants repository is the top-level `tenantsRepoUrl` there, as before. Only `clusters` is
set: the chart's `repoURL` (`gitops-{cluster}`), `path` (`30-policy`), `revision` and `tenantsRevision` (both `main`) still apply.
With no `clusters.yaml` beside `cluster.yaml` (a cluster before `apron fleet add`) the block is left out.

The broker reads each repository with an installation token of the GitHub App in `platform-system/github-app-creds`, narrowed to
that one repository and `contents: read`. The App needs no new permission (it already reads each cluster's GitOps repository the
same way), but it must be installed on every tenants repository named here: automatic when its installation covers all of the
owner's repositories, otherwise add each tenants repository to the installation.

- **`clearance:`** read by the cluster that runs the Clearance core (AW-7). A record with `gate: true` runs the Argo CD gate, so the
  core trusts that cluster's service-account tokens: Apron renders one `foreignClusters` entry (the core's
  `CLEARANCE_FOREIGN_CLUSTERS`, Clearance 0.58.0+) with the record's `serviceAccountIssuer`, its key set (the one JWKS helper: an EKS
  issuer by shape, else `issuerType` or `jwksUrl` on this block) and these service accounts: the Argo CD plugin
  (`argocd-apps/argocd-apps-repo-server`) and the agent (`clearance-system/clearance-argocd-agent`). The PreSync wait Job has no
  account of its own (it runs as its destination namespace's `default`, and the gate's admission policy refuses a `serviceAccountName`),
  so it is trusted only in the namespaces `waitNamespaces: [<ns>, ...]` names, as `<ns>/default`, never by glob. This is authentication
  only: the core authorizes by its verifier, provider and delegate lists, and a foreign `default` account is in none unless
  `clearance.extraProviders` (the wait provider, no kinds) names it. `serviceAccounts: [<namespace>/<name>, ...]` replaces
  that default list for one cluster. A cluster with no `clearance:` block adds
  nothing; a gate record with no `serviceAccountIssuer`, two records with one issuer, or a pin of `versions.clearance.chart` before 0.58.0
  is refused at render. When any entry exists Tower's cluster (`tower.cluster`) is an entry of the list too (the core refuses one issuer
  in both forms); with none, the single `foreignCluster` renders as before, which is the lab. `apron fleet add` writes
  `clearance: {gate: true}` for a cluster whose `cluster.yaml` turns `clearance.gate.enabled` on, and keeps what a person set.
  Adding a cluster to the fleet adds its entry on the next render of the core's cluster, with no change to Apron.

## Adding a cluster

1. `apron fleet add --from <cluster repo> --fleet <hub repo>/clusters.yaml` writes or updates the record.
2. `apron render --out <hub repo>`: the control plane's `50-glidepath/glidepath-control-plane/values.yaml` gains the record's
   `policyValidation.clusters` entry only through this render (`apron fleet add` prints this step when the fleet file sits beside
   the hub's `cluster.yaml`). Without it the new cluster's Clearance gate fails closed.
3. Commit `clusters.yaml` and the rendered files together in one PR, then sync the hub's `cluster-registry` Application (manual
   by design) and let the control plane sync.

A cluster that composes SecretStores (any cluster with Crossplane and the catalog) also needs its own
`00-bootstrap/cluster-registry` Application reading the hub's `clusters.yaml` (Apron renders it on every cluster with the service catalog): Crossplane
looks the record up on the local cluster only.

Move values between files in two steps when an Argo CD Application's own spec changes in the same change: add the new
value file first, remove the old values after it is live. Done in one commit (2026-10-08), the child Application
synced the new values with its old spec for ~10 minutes, emptying the Glidepath registry until the next sync.
