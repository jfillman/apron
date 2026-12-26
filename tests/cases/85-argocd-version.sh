# tests/cases/85-argocd-version.sh (see tests/run.sh)
# group: render
# secs: 2
# needs: lab
echo "== 1-av. Argo CD: both instances run one version (versions.argocdImageTag = the vendored 01-argocd-platform/install.yaml)"
AT="$(sed -n 's/^  argocdImageTag: \(v[0-9.]*\)$/\1/p' versions.yaml)"
[ -n "${AT}" ] && ok "argocd version: versions.argocdImageTag is ${AT}" || bad "argocd version: versions.argocdImageTag is missing"
for d in dev prod; do
  IM="$(grep -oE 'quay\.io/argoproj/argocd:[^ ]+' "${LAB}/${d}/01-argocd-platform/install.yaml")"
  [ "$(printf '%s\n' "${IM}" | wc -l | tr -d ' ')" -ge 8 ] && [ "$(printf '%s\n' "${IM}" | sort -u)" = "quay.io/argoproj/argocd:${AT}" ] \
    && ok "argocd version (${d}): every image of the first instance is ${AT}" || bad "argocd version (${d}): the first instance runs $(printf '%s\n' "${IM}" | sort | uniq -c | tr '\n' ' ')"
  has "${LAB}/${d}/01-argocd-platform/argocd-apps-install/application.yaml" "^            tag: \"${AT}\"\$" "argocd version (${d}): the second instance's image tag is ${AT}"
done
has ".github/workflows/fresh-cluster.yaml" "^      ARGOCD_VERSION: ${AT}\$" "argocd version: the fresh-cluster test's CLI is ${AT}"
has "tests/appset/go.mod" "^	github\.com/argoproj/argo-cd/v3 ${AT}\$" "argocd version: the ApplicationSet test runs ${AT}'s controller"
