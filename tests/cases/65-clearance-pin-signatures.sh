# tests/cases/65-clearance-pin-signatures.sh (see tests/run.sh)
# group: policy
# secs: 5
echo "== 65. hack/verify_clearance_pins.py: what the signature check verifies, and against which identity (no network: --list)"
V="$(python3 -c 'import yaml; print(yaml.safe_load(open("versions.yaml"))["versions"]["clearance"]["chart"])')"
out="$(python3 hack/verify_clearance_pins.py --list 2>&1)" && ok "pin list builds" || bad "pin list fails: ${out}"
n="$(grep -c . <<<"${out}")"
want="$(python3 -c 'import yaml; c=yaml.safe_load(open("versions.yaml"))["versions"]["clearance"]; print(sum(1 for k in ("cmpImage","waitImage","argocdAgentImage","observeK8sImage","observeAWSImage","witnessImage","previousWaitImage","imageDigest","slackImageDigest","grcImageDigest","vantaMockImageDigest","chart","argocdAgentChart","observeK8sChart","observeAWSChart") if c.get(k)))')"
[ "${n}" = "${want}" ] && ok "every Clearance pin is listed (${n})" || bad "listed ${n} pins, versions.yaml has ${want}"
grep -E "^chart	[^	]+/charts/clearance:${V}	https://github.com/[^/]+/clearance/\.github/workflows/release\.yaml@refs/tags/v${V}$" <<<"${out}" >/dev/null \
  && ok "the chart is checked against the release workflow at v${V}" || bad "chart identity is not the release workflow at v${V}"
if grep -q '^previousWaitImage' <<<"${out}"; then
  grep -E '^previousWaitImage	.*	regexp \^https://github\\\.com/' <<<"${out}" >/dev/null \
    && ok "previousWaitImage may come from any release (regexp identity)" || bad "previousWaitImage does not use the any-release regexp"
fi
grep -q 'jfillman' hack/verify_clearance_pins.py && bad "the check hardcodes an owner" || ok "no owner hardcoded in the check"
D="$(mktemp -d "${TMP}/pins-XXXXXX")"
printf 'versions:\n  clearance:\n    chart: 1.0.0\n    cmpImage: not-a-digest-ref\n' > "${D}/v.yaml"
python3 hack/verify_clearance_pins.py --versions "${D}/v.yaml" --list >/dev/null 2>&1; rc=$?
[ "${rc}" = "2" ] && ok "a malformed pin is refused before any network call" || bad "a malformed pin exits ${rc}, want 2"

# signingRepositories: a pin can name the repository that signed it. A fake cosign holds who signed what, so the whole
# command (issuer, identity flag, identity) is checked and not only what --list prints; the real one runs in install-checks.
mkdir -p "${D}/bin"
cat > "${D}/bin/cosign" <<'PY'
#!/usr/bin/env python3
import os, re, sys
a = sys.argv[1:]
if len(a) != 6 or a[0] != "verify" or a[2:4] != ["--certificate-oidc-issuer", "https://token.actions.githubusercontent.com"]:
    sys.exit(f"unexpected arguments: {a}")
repo, tag = ("old-org/clearance", "v1.0.0") if a[1].endswith("b" * 64) else (os.environ["NEW_SIGNER"], "v1.1.0")
signer = f"https://github.com/{repo}/.github/workflows/release.yaml@refs/tags/{tag}"
good = {"--certificate-identity": lambda: a[5] == signer,
        "--certificate-identity-regexp": lambda: bool(re.search(a[5], signer))}[a[4]]()
sys.exit(0 if good else "none of the expected identities matched")
PY
chmod +x "${D}/bin/cosign"
# pins <file> [signingRepositories value]: new-org's release 1.1.0, and the previous wait image, which old-org signed.
pins() {
  { printf 'versions:\n  clearance:\n    chart: 1.1.0\n    imageDigest: sha256:%064d\n' 0
    printf '    waitImage: registry.example/new-org/clearance-wait@sha256:%064d\n' 0
    printf '    previousWaitImage: registry.example/new-org/clearance-wait@sha256:%s\n' "$(printf 'b%.0s' $(seq 64))"
    [ $# -lt 2 ] || printf '    signingRepositories: %s\n' "$2"; } > "$1"
}
# verify <file> [who signed 1.1.0]: prints the output, then the exit code on the last line.
verify() { local o rc; o="$(NEW_SIGNER="${2:-new-org/clearance}" PATH="${D}/bin:${PATH}" python3 hack/verify_clearance_pins.py --versions "$1" 2>&1)"; rc=$?; printf '%s\nrc=%s\n' "${o}" "${rc}"; }
pins "${D}/default.yaml"
pins "${D}/override.yaml" '{previousWaitImage: old-org/clearance}'
RX='@refs/tags/v[0-9]+\.[0-9]+\.[0-9]+$'
got="$(python3 hack/verify_clearance_pins.py --versions "${D}/default.yaml" --list | cut -f1,3)"
want="$(printf '%s\n' "waitImage	https://github.com/new-org/clearance/.github/workflows/release.yaml@refs/tags/v1.1.0" \
  "previousWaitImage	regexp ^https://github\\.com/new\\-org/clearance/\\.github/workflows/release\\.yaml${RX}" \
  "imageDigest	https://github.com/new-org/clearance/.github/workflows/release.yaml@refs/tags/v1.1.0" \
  "chart	https://github.com/new-org/clearance/.github/workflows/release.yaml@refs/tags/v1.1.0")"
[ "${got}" = "${want}" ] && ok "no signingRepositories: every pin keeps the default identity" || bad "default identities changed: ${got}"
got="$(python3 hack/verify_clearance_pins.py --versions "${D}/override.yaml" --list | cut -f1,3)"
[ "${got}" = "$(sed '/^previousWaitImage/s/new\\-org/old\\-org/' <<<"${want}")" ] \
  && ok "an entry changes the repository of its own pin's identity and nothing else" || bad "override identities: ${got}"
v="$(verify "${D}/override.yaml")"
grep -qx 'rc=0' <<<"${v}" && grep -q '^4 of 4 ' <<<"${v}" && ok "a pin signed by the repository it names is accepted" || bad "override refused: ${v}"
v="$(verify "${D}/default.yaml")"
grep -qx 'rc=1' <<<"${v}" && grep -q '^FAIL  previousWaitImage' <<<"${v}" && grep -q '^3 of 4 ' <<<"${v}" \
  && ok "the same pin without its entry is refused" || bad "a pin signed by another repository passed: ${v}"
pins "${D}/wrong.yaml" '{previousWaitImage: other-org/clearance}'
v="$(verify "${D}/wrong.yaml")"
grep -qx 'rc=1' <<<"${v}" && grep -q '^FAIL  previousWaitImage' <<<"${v}" && ok "a pin that names the wrong repository is refused" || bad "wrong repository passed: ${v}"
v="$(verify "${D}/override.yaml" old-org/clearance)"
grep -qx 'rc=1' <<<"${v}" && grep -q '^1 of 4 ' <<<"${v}" \
  && ok "one pin's entry does not admit that repository for the other pins" || bad "an entry loosened other pins: ${v}"
pins "${D}/exact.yaml" '{waitImage: old-org/clearance}'
python3 hack/verify_clearance_pins.py --versions "${D}/exact.yaml" --list | grep -qxF "waitImage	registry.example/new-org/clearance-wait@sha256:$(printf '%064d' 0)	https://github.com/old-org/clearance/.github/workflows/release.yaml@refs/tags/v1.1.0" \
  && ok "a current pin's entry keeps the exact tag" || bad "a current pin's entry loosens the tag"
while IFS= read -r val; do
  pins "${D}/bad.yaml" "${val}"
  v="$(verify "${D}/bad.yaml")"
  grep -qx 'rc=2' <<<"${v}" && grep -q '^error: versions.clearance.signingRepositories' <<<"${v}" && ! grep -qE '^(ok|FAIL) ' <<<"${v}" \
    && ok "refused before verifying: signingRepositories: ${val:-(empty)}" || bad "signingRepositories: ${val:-(empty)} is not refused: ${v}"
done <<'BAD'

{}
old-org/clearance
[old-org/clearance]
{previousWaitImage: }
{previousWaitImage: ""}
{previousWaitImage: clearance}
{previousWaitImage: old-org/}
{previousWaitImage: old-org/..}
{previousWaitImage: old-org/clearance/x}
{previousWaitImage: "old-org/clearance\n"}
{previousWaitImage: https://github.com/old-org/clearance}
{previousWaitImage: "old-org/.*"}
{previousWaitImage: "(old-org|new-org)/clearance"}
{previousWaitImage: [old-org/clearance, new-org/clearance]}
{previousWaitimage: old-org/clearance}
{witnessImage: old-org/clearance}
BAD
