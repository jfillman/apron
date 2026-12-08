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
   (it skips what is done), or by hand, in this order and never the delete first:
   - `kubectl --context <name> -n argocd wait --for=condition=Ready externalsecret/github-app-repo-creds --timeout=300s`
   - `argocd --core --kube-context <name> repo get <the cluster's GitOps repo URL> --refresh -o json` must show
     `connectionState.status` `Successful`;
   - only then `kubectl --context <name> -n argocd delete secret argocd-repo-creds-<owner>` (and the same in `argocd-apps`
     if the bootstrap Secret was planted there).
   Two repo-creds Secrets for one URL leave Argo CD no defined winner: when the bootstrap token expires every repository
   under the owner fails intermittently. `python3 hack/check_repo_creds.py --context <name>` fails when two share a URL.
6. `apron verify --out DIR` for a health summary (it also runs that duplicate check and fails on one).
