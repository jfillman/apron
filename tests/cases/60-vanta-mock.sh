# tests/cases/60-vanta-mock.sh (see tests/run.sh)
# group: render
# secs: 12
echo "== 60. Clearance Vanta test double (clearance.vantaMock.enabled; docs/clearance-vanta-mock.md)"
INF=https://infisical.example.com/api
ISS=https://oidc.eks.us-east-1.amazonaws.com/id/EEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE
GRC_D=sha256:5555555555555555555555555555555555555555555555555555555555555555
MOCK_D=sha256:6666666666666666666666666666666666666666666666666666666666666666
VM_COMMON=(--repo-url https://github.com/acme/gitops-eks-vm --scm-owner acme --domain eks-vm.aws.example.dev --set infisical.host=false
  --set infisical.url="${INF}" --set "issuer=${ISS}" --tower-cluster eks-man --set tower.domain=eks-man.aws.example.dev
  --set "tower.issuer=${ISS}" --set versions.clearance.chart=0.59.0)
VM_ON=(--set clearance.vantaMock.enabled=true --set clearance.vantaMock.clientId=clearance-grc-mock
  --set clearance.vantaMock.evidenceResourceId=mock-evidence --set clearance.vantaMock.reportResourceId=mock-report
  --set 'clearance.vantaMock.envs=[dev]' --set versions.clearance.grcImageDigest="${GRC_D}" --set versions.clearance.vantaMockImageDigest="${MOCK_D}")
# off: nothing of it renders
rm -rf "${TMP}/vm-off"
new "${TMP}/vm-off" dev eks-vm eks "${VM_COMMON[@]}"
render_ok "${TMP}/vm-off" "vanta mock off"
[ ! -e "${TMP}/vm-off/55-clearance/vanta-mock" ] && ok "vanta mock off: no vanta-mock directory" || bad "vanta mock off: vanta-mock rendered"
if grep -rqi "vanta" "${TMP}/vm-off" --exclude=cluster.yaml; then bad "vanta mock off: a file names vanta"; else ok "vanta mock off: nothing names vanta"; fi
# on
rm -rf "${TMP}/vm-on"
new "${TMP}/vm-on" dev eks-vm eks "${VM_COMMON[@]}" "${VM_ON[@]}"
python3 hack/check.py --cluster "${TMP}/vm-on/cluster.yaml" >/dev/null 2>"${TMP}/vm-on.err" && ok "vanta mock on passes check" || bad "vanta mock on fails check: $(head -1 "${TMP}/vm-on.err")"
render_ok "${TMP}/vm-on" "vanta mock on"
VM="${TMP}/vm-on/55-clearance/vanta-mock"
for f in application namespace pki secrets workload networkpolicy; do
  [ -f "${VM}/${f}.yaml" ] && ok "vanta mock on: ${f}.yaml rendered" || bad "vanta mock on: ${f}.yaml missing"
done
CA="${TMP}/vm-on/55-clearance/clearance/application.yaml"
has "${CA}" 'baseUrl: https://vanta-mock\.vanta-mock\.svc:8443' "vanta mock on: grc's hub is the double, https"
has "${CA}" 'caSecret: \{name: vanta-mock-ca-trust, key: ca\.crt\}' "vanta mock on: grc trusts the double's CA"
has "${CA}" 'existingSecret: clearance-grc$' "vanta mock on: grc's Secret"
has "${CA}" 'digest: "sha256:5555' "vanta mock on: grc image pinned by digest"
has "${CA}" 'envs: \["dev"\]' "vanta mock on: grc.envs"
has "${CA}" 'linkBase: "https://clearance\.eks-vm\.aws\.example\.dev"' "vanta mock on: the link back is the Clearance UI"
has "${CA}" 'internet: false' "vanta mock on: no internet rule for grc"
has "${VM}/workload.yaml" 'image: ghcr\.io/acme/clearance-vanta-mock@sha256:6666' "vanta mock on: the double's image pinned by digest"
has "${VM}/workload.yaml" 'automountServiceAccountToken: false' "vanta mock on: no API token"
has "${VM}/workload.yaml" 'readOnlyRootFilesystem: true' "vanta mock on: read-only root"
has "${VM}/workload.yaml" 'fsGroup: 65532' "vanta mock on: the non-root process can read its 0440 Secret volumes"
has "${VM}/networkpolicy.yaml" 'app\.kubernetes\.io/component: grc' "vanta mock on: only the grc pod is admitted"
has "${VM}/networkpolicy.yaml" 'egress: \[\]' "vanta mock on: no egress"
has "${VM}/secrets.yaml" 'key: clearance-vanta-mock-client-secret\}' "vanta mock on: the one Infisical key"
if grep -rnE 'client-secret: |stringData|kind: Secret$' "${VM}" | grep -v ExternalSecret >/dev/null; then bad "vanta mock on: a Secret with a value is rendered"; else ok "vanta mock on: no Secret value in git"; fi
# refusals
rm -rf "${TMP}/vm-prod"
new "${TMP}/vm-prod" prod eks-vp eks "${VM_COMMON[@]}" "${VM_ON[@]}"
err="$(python3 hack/check.py --cluster "${TMP}/vm-prod/cluster.yaml" 2>&1 >/dev/null)"
grep -q "refused on an upper-zone" <<<"${err}" && ok "vanta mock: refused on a prod cluster" || bad "vanta mock: prod accepted (${err})"
rm -rf "${TMP}/vm-old"
new "${TMP}/vm-old" dev eks-vm eks "${VM_COMMON[@]}" "${VM_ON[@]}" --set versions.clearance.chart=0.58.0
err="$(python3 hack/check.py --cluster "${TMP}/vm-old/cluster.yaml" 2>&1 >/dev/null)"
grep -q "needs versions.clearance.chart 0.59.0" <<<"${err}" && ok "vanta mock: refused on an older chart" || bad "vanta mock: old chart accepted (${err})"
rm -rf "${TMP}/vm-nodigest"
new "${TMP}/vm-nodigest" dev eks-vm eks "${VM_COMMON[@]}" --set clearance.vantaMock.enabled=true --set clearance.vantaMock.clientId=c \
  --set clearance.vantaMock.evidenceResourceId=e --set clearance.vantaMock.reportResourceId=r --set 'clearance.vantaMock.envs=[dev]' \
  --set versions.clearance.grcImageDigest= --set versions.clearance.vantaMockImageDigest=   # versions.yaml pins both since 0.59.0: unset them here
err="$(python3 hack/check.py --cluster "${TMP}/vm-nodigest/cluster.yaml" 2>&1 >/dev/null)"
grep -q "vantaMockImageDigest" <<<"${err}" && ok "vanta mock: refused without the image digests" || bad "vanta mock: no digest accepted (${err})"
for bad_lb in 'https://:443' 'https://clearance.example.com:bad' 'https://clearance.example.com/path' 'http://clearance.example.com' 'https://a b.example.com'; do
  rm -rf "${TMP}/vm-lb"
  new "${TMP}/vm-lb" dev eks-vm eks "${VM_COMMON[@]}" "${VM_ON[@]}" --set "clearance.vantaMock.linkBase=${bad_lb}"
  err="$(python3 hack/check.py --cluster "${TMP}/vm-lb/cluster.yaml" 2>&1 >/dev/null)"
  grep -q "linkBase must be an https origin" <<<"${err}" && ok "vanta mock: linkBase ${bad_lb} refused" || bad "vanta mock: linkBase ${bad_lb} accepted (${err})"
done
rm -rf "${TMP}/vm-lb"
new "${TMP}/vm-lb" dev eks-vm eks "${VM_COMMON[@]}" "${VM_ON[@]}" --set "clearance.vantaMock.linkBase=https://clearance.example.com:8443"
python3 hack/check.py --cluster "${TMP}/vm-lb/cluster.yaml" >/dev/null 2>&1 && ok "vanta mock: an https origin with a port passes" || bad "vanta mock: an https origin with a port refused"
rm -rf "${TMP}/vm-noes"
new "${TMP}/vm-noes" dev eks-vm eks "${VM_COMMON[@]}" "${VM_ON[@]}" --set components.externalSecrets=false
err="$(python3 hack/check.py --cluster "${TMP}/vm-noes/cluster.yaml" 2>&1 >/dev/null)"
grep -q "needs components.externalSecrets" <<<"${err}" && ok "vanta mock: refused without ExternalSecrets" || bad "vanta mock: accepted without ExternalSecrets (${err})"
