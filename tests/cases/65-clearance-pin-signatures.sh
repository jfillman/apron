# tests/cases/65-clearance-pin-signatures.sh (see tests/run.sh)
# group: policy
# secs: 2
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
