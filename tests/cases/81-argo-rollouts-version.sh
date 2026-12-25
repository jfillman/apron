# tests/cases/81-argo-rollouts-version.sh (see tests/run.sh)
# group: render
# secs: 8
# needs: lab
echo "== 81. argo-rollouts: components.argoRollouts.version picks the vendored manifest (RO-3)"
AR=10-crds-operators/argo-rollouts
DIGEST=sha256:d7babc830430e74443c82d28b2831f91ca2c84c64d849ff66cf0d26932cd4544
# Default (the lab pair): v1.9.1, in its original place, tag only, no recursion, no v1.9.3 directory.
for D in "${LAB}/dev" "${LAB}/prod"; do
  has "${D}/${AR}/install.yaml" 'image: quay.io/argoproj/argo-rollouts:v1.9.1$' "default (${D##*/}): v1.9.1 controller"
  if [ -e "${D}/${AR}/v1.9.3" ] || grep -q 'recurse' "${D}/${AR}/application.yaml"; then bad "default (${D##*/}): v1.9.3 rendered"; else ok "default (${D##*/}): no v1.9.3 directory, no recursion"; fi
done
# v1.9.3: its own directory, the digest, recursion, and the v1.9.1 file gone.
new "${TMP}/ro193" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set components.argoRollouts.version=v1.9.3
render_ok "${TMP}/ro193" "argo-rollouts v1.9.3"
python3 hack/check.py --cluster "${TMP}/ro193/cluster.yaml" >/dev/null && ok "v1.9.3 passes check" || bad "v1.9.3 fails check"
has "${TMP}/ro193/${AR}/v1.9.3/install.yaml" "image: quay.io/argoproj/argo-rollouts:v1.9.3@${DIGEST}\$" "v1.9.3: controller pinned by digest"
has "${TMP}/ro193/${AR}/application.yaml" '^      recurse: true$' "v1.9.3: the Application recurses into the version directory"
if [ -e "${TMP}/ro193/${AR}/install.yaml" ]; then bad "v1.9.3: v1.9.1 install.yaml also rendered"; else ok "v1.9.3: v1.9.1 install.yaml not rendered"; fi
has "${TMP}/ro193/${AR}/v1.9.3/install.yaml" 'cpu: 100m' "v1.9.3: controller requests patch kept"
has "${TMP}/ro193/${AR}/v1.9.3/install.yaml" 'name: argo-rollouts-notification-secret' "v1.9.3 on the control plane: the notification Secret is kept (isControlPlane)"
# A cluster.yaml that still says `argoRollouts: true` keeps v1.9.1; an unknown version is refused.
new "${TMP}/ro-bool" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
  --set components.argoRollouts=true
render_ok "${TMP}/ro-bool" "argoRollouts: true"
has "${TMP}/ro-bool/${AR}/install.yaml" 'image: quay.io/argoproj/argo-rollouts:v1.9.1$' "argoRollouts: true: v1.9.1"
# v1.10.2 and v1.11.0 can leave a Rollout stuck (argo-rollouts#5316, docs/argo-rollouts.md), so neither may be chosen.
for V in v1.10.2 v1.11.0; do
  new "${TMP}/ro-${V}" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod \
    --set components.argoRollouts.version=${V}
  if OUT="$(python3 hack/check.py --cluster "${TMP}/ro-${V}/cluster.yaml" 2>&1)"; then bad "${V} passes check"
  elif grep -q "argoRollouts.version must be one of.*argo-rollouts/issues/5316" <<<"${OUT}"; then ok "${V} is refused, with the reason"; else bad "${V} is refused for another reason"; fi
done
# The digest check: a vendored manifest whose controller image has only a tag is refused.
mkdir -p "${TMP}/ro-tag/v1.9.3"
sed "s#@${DIGEST}##" "templates/${AR}/v1.9.3/install.yaml" > "${TMP}/ro-tag/v1.9.3/install.yaml"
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
sys.exit(0 if any('missing' in x and 'v1.9.3' in x for x in p) else 1)" "${TMP}/ro-missing"; then ok "a missing v1.9.3 manifest is refused"; else bad "a missing v1.9.3 manifest passes the check"; fi
