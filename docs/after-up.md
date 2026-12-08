After `apron up` applies the root app-of-apps, these steps stay with a person. `<name>` is this cluster's name.

1. Manual syncs, in this order (they have no automated sync policy on purpose):
   - the infrastructure Applications under `10-crds-operators/` whose `application.yaml` has no `automated:` block
     (Crossplane first, then external-secrets, then the rest), then `40-observability/`;
   - `00-bootstrap/cluster-registry` once the fleet's clusters.yaml carries this cluster (`apron fleet add`);
   - on a control-plane cluster, the Glidepath control-plane and catalog Applications (names in the rendered tree).
   `argocd app sync <app> --kube-context <name>`, or the Argo CD UI.
2. Cluster identity (kiac, kind): `apron identity --out DIR`, then publish the keys:
   `hack/cluster-identity.sh publish --context <name> --issuer <issuer> --out <site dir>` (docs/cluster-identity.md).
3. Readiness flags: after verifying the cluster live, set them to true in the fleet's clusters.yaml
   (`airframe: { cicdReady, crossplaneReady, ... }`, docs/clusters-file.md) and sync the registry.
4. Provider ServiceAccount hash re-pins: Crossplane provider ServiceAccounts carry a revision hash; after the
   providers go Healthy, re-pin any IAM trust or RBAC that names them (`kubectl --context <name> -n crossplane-system
   get sa`), e.g. the cloud roles in Airframe `docs/admin/cloud-credentials.md`.
5. Retire the bootstrap repo credential. `apron up` does this itself when it finds `github-app-repo-creds` Ready; on a
   cluster already running, or when the manual syncs above finished after `up` ended, run `apron up --out DIR` again
   (it skips what is done), or by hand, in this order and never the delete first. Do the three steps for `argocd`, and then
   again, whole, for `argocd-apps` if a bootstrap Secret was planted there (its ExternalSecret is separate):
   - `kubectl --context <name> -n <ns> wait --for=condition=Ready externalsecret/github-app-repo-creds --timeout=300s`
   - `python3 hack/check_app_creds.py --context <name> --namespace <ns> --repo <repo URL> [--repo ...]` must exit 0 with
     EVERY private repository the owner-wide bootstrap credential serves: the cluster's GitOps repo, the tenants repo (the rendered `tenantsRepoURL`: by default `<scm.owner>/<cluster repo name>-tenants`, under the bootstrap owner, not the cluster repo's owner), the fleet
     repo (`fleet.repoURL`, default the cluster repo) and the owner's `airframe.git` and `glidepath.git`, and `check-rides.git` when Glidepath's check-rides
     Application is rendered. Also every repository a live Application's `source.repoURL` names under the owner (`kubectl --context <name> get applications.argoproj.io -A -o json`, naming the target cluster, not the current context), e.g. check-rides after Glidepath was disabled (the root Application does not prune it). Argo CD picks a credential by string prefix on the normalized URL and the bootstrap Secret's URL is `https://<host>/<owner>` with no trailing slash, so it also serves `https://<host>/<owner>-tools/...`: include every repository whose URL starts with that text, not only those under `<owner>/`. A repository whose URL does not start with it is not served: leave it out. Build the live list after the wait in the first step, just before the check; an Application created between that read and the delete is not covered.
     It uses ONLY the App credential: it mints an installation token from the App's id, installation id and private key and
     runs `git ls-remote` (from an empty directory, so no checkout's git config applies) with that token, never the bootstrap token, printing no secret and leaving nothing behind.
     (`argocd repo get` is no proof: with two credentials for one URL prefix Argo CD may be using the old one, and it does not
     apply to a repository configured only through a credential template.) A failure or a missing tool means keep the
     bootstrap Secret and fix the App credential first;
   - only then `kubectl --context <name> -n <ns> delete secret argocd-repo-creds-<owner>`.
   Two repo-creds Secrets for one URL leave Argo CD no defined winner: when the bootstrap token expires every repository
   under the owner fails intermittently. `python3 hack/check_repo_creds.py --context <name>` fails when two share a URL.
6. `apron verify --out DIR` for a health summary (it also runs that duplicate check and fails on one).
