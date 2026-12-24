# tests/cases/81-argo-rollouts-version.sh (see tests/run.sh)
# group: render
# secs: 8
# needs: lab
echo "== 81. argo-rollouts: components.argoRollouts.version picks the vendored manifest (RO-3)"
AR=10-crds-operators/argo-rollouts
DIGEST=sha256:33929dffd2f74bb328e16b0575c821a5afcee0c032465145b6ffd2ba491212fb
# Default (the lab pair): v1.9.1, in its original place, tag only, no recursion, no v1.11.0 directory.
for D in "${LAB}/dev" "${LAB}/prod"; do
  has "${D}/${AR}/install.yaml" 'image: quay.io/argoproj/argo-rollouts:v1.9.1$' "default (${D##*/}): v1.9.1 controller"
  if [ -e "${D}/${AR}/v1.11.0" ] || grep -q 'recurse' "${D}/${AR}/application.yaml"; then bad "default (${D##*/}): v1.11.0 rendered"; else ok "default (${D##*/}): no v1.11.0 directory, no recursion"; fi
done
# v1.11.0: its own directory, the digest, recursion, and the v1.9.1 file gone.
new "${TMP}/ro111" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set components.argoRollouts.version=v1.11.0
render_ok "${TMP}/ro111" "argo-rollouts v1.11.0"
python3 hack/check.py --cluster "${TMP}/ro111/cluster.yaml" >/dev/null && ok "v1.11.0 passes check" || bad "v1.11.0 fails check"
has "${TMP}/ro111/${AR}/v1.11.0/install.yaml" "image: quay.io/argoproj/argo-rollouts:v1.11.0@${DIGEST}\$" "v1.11.0: controller pinned by digest"
has "${TMP}/ro111/${AR}/application.yaml" '^      recurse: true$' "v1.11.0: the Application recurses into the version directory"
if [ -e "${TMP}/ro111/${AR}/install.yaml" ]; then bad "v1.11.0: v1.9.1 install.yaml also rendered"; else ok "v1.11.0: v1.9.1 install.yaml not rendered"; fi
has "${TMP}/ro111/${AR}/v1.11.0/install.yaml" 'cpu: 100m' "v1.11.0: controller requests patch kept"
has "${TMP}/ro111/${AR}/v1.11.0/install.yaml" 'name: argo-rollouts-notification-secret' "v1.11.0 on the control plane: the notification Secret is kept (isControlPlane)"
# A cluster.yaml that still says `argoRollouts: true` keeps v1.9.1; an unknown version is refused.
new "${TMP}/ro-bool" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set components.argoRollouts=true
render_ok "${TMP}/ro-bool" "argoRollouts: true"
has "${TMP}/ro-bool/${AR}/install.yaml" 'image: quay.io/argoproj/argo-rollouts:v1.9.1$' "argoRollouts: true: v1.9.1"
new "${TMP}/ro-bad" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set components.argoRollouts.version=v1.10.2
if python3 hack/check.py --cluster "${TMP}/ro-bad/cluster.yaml" >/dev/null 2>&1; then bad "an unvendored version passes check"; else ok "an unvendored version is refused"; fi
# The digest check: a vendored manifest whose controller image has only a tag is refused.
mkdir -p "${TMP}/ro-tag/v1.11.0"
sed "s#@${DIGEST}##" "templates/${AR}/v1.11.0/install.yaml" > "${TMP}/ro-tag/v1.11.0/install.yaml"
if python3 -I -c "
import sys; sys.path.insert(0, 'hack')
import check
sys.exit(0 if check.rollouts_digest_problems(sys.argv[1]) else 1)" "${TMP}/ro-tag"; then ok "a tag-only controller image is refused"; else bad "a tag-only controller image passes the digest check"; fi
if python3 -I -c "
import sys; sys.path.insert(0, 'hack')
import check
sys.exit(1 if check.rollouts_digest_problems() else 0)"; then ok "the vendored manifests pass the digest check"; else bad "the vendored manifests fail the digest check"; fi
# A supported version whose manifest is missing is refused (not exempted like the legacy tag-only one).
mkdir -p "${TMP}/ro-missing"
cp "templates/${AR}/install.yaml" "${TMP}/ro-missing/install.yaml"
if python3 -I -c "
import sys; sys.path.insert(0, 'hack')
import check
p = check.rollouts_digest_problems(sys.argv[1])
sys.exit(0 if any('missing' in x and 'v1.11.0' in x for x in p) else 1)" "${TMP}/ro-missing"; then ok "a missing v1.11.0 manifest is refused"; else bad "a missing v1.11.0 manifest passes the check"; fi
