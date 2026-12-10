# tests/cases/68-policy-validation-tenants.sh (see tests/run.sh)
# group: render
# secs: 6
# needs: lab
echo "== glidepath#321: the control plane names every other cluster's tenants repository (policyValidation.clusters)"
PV="${TMP}/policy-validation-tenants"; mkdir -p "${PV}/dev" "${PV}/prod"
cp "${LAB}/dev/cluster.yaml" "${PV}/dev/cluster.yaml"
cp "${LAB}/prod/cluster.yaml" "${PV}/prod/cluster.yaml"
VALS="${PV}/dev/50-glidepath/glidepath-control-plane/values.yaml"
fleet() { # fleet FILE [extra lines appended to the file]
  cat >"$1" <<YML
scm: {owner: acme}
clusters:
  - name: hangar-dev
    zone: lower
    roles: [control-plane, workloads]
    tenantsRepo: gitops-cluster-hangar-dev-tenants
  - name: hangar-prod
    zone: upper
    roles: [workloads, platform-services]
    tenantsRepo: gitops-cluster-hangar-prod-tenants
    glidepath: {relaySecretName: cluster-hangar-prod-relay-token}
${2:-}
YML
}
# pv FILE: policyValidation.clusters of the rendered values, as `cluster url` lines (yaml when installed, else the one flow line)
pv() { python3 - "$1" <<'PY'
import json, re, sys
t = open(sys.argv[1]).read()
try:
    import yaml
    d = (yaml.safe_load(t) or {}).get("policyValidation")
except ImportError:
    m = re.search(r"^policyValidation:\n  clusters: (\{.*\})$", t, re.M)
    d = {"clusters": json.loads(m.group(1))} if m else None
if d is None:
    print("none"); raise SystemExit
assert set(d) == {"clusters"}, d   # only clusters: the chart keeps its repoURL/path/revision defaults
for k, x in d["clusters"].items():
    assert set(x) == {"tenantsRepoURL"}, x
    print(k, x["tenantsRepoURL"])
PY
}
rend() { python3 hack/render.py --cluster "${PV}/dev/cluster.yaml" 2>&1; }

# 1. no fleet file (a cluster before `apron fleet add`): nothing renders, the render passes
rend >"${PV}/out" || bad "render with no fleet file failed: $(head -3 "${PV}/out")"
[ "$(pv "${VALS}")" = none ] && ok "no fleet file: no policyValidation block" || bad "no fleet file: $(pv "${VALS}")"

# 2. the lab pair: hangar-prod's record gives its URL under the fleet's owner; the control plane's own is not listed
fleet "${PV}/dev/clusters.yaml"
rend >"${PV}/out" || bad "render with the lab fleet failed: $(head -3 "${PV}/out")"
[ "$(pv "${VALS}")" = "hangar-prod https://github.com/acme/gitops-cluster-hangar-prod-tenants.git" ] \
  && ok "policyValidation.clusters.hangar-prod.tenantsRepoURL from its record; the control plane is not listed" || bad "lab fleet: $(pv "${VALS}")"
grep -q '^tenantsRepoUrl: https://github.com/acme/gitops-cluster-hangar-dev-tenants.git$' "${VALS}" \
  && ok "the control plane's own tenantsRepoUrl is unchanged" || bad "tenantsRepoUrl changed: $(grep '^tenantsRepoUrl' "${VALS}")"
leftovers="$(grep -n '@@' "${VALS}")"; [ -z "${leftovers}" ] && ok "no @@ left in the control-plane values" || bad "leftover @@: ${leftovers}"

# 3. the URL is the one the cluster's own render uses for @@TENANTS_REPO_URL@@: the record `apron fleet add` writes for hangar-prod
own="$(python3 hack/render.py --cluster "${PV}/prod/cluster.yaml" --print-values | python3 -c 'import json,sys; print(json.load(sys.stdin)["tenantsRepoURL"])')"
fleet "${PV}/dev/clusters.yaml"
python3 hack/apron_fleet.py add --fleet "${PV}/dev/clusters.yaml" \
  --values-json "$(python3 hack/render.py --cluster "${PV}/prod/cluster.yaml" --print-values)" >/dev/null 2>&1 || bad "fleet add for hangar-prod failed"
rend >"${PV}/out" || bad "render after fleet add failed: $(head -3 "${PV}/out")"
[ -n "${own}" ] && [ "$(pv "${VALS}")" = "hangar-prod ${own}" ] \
  && ok "the fleet record gives the same URL as hangar-prod's own tenantsRepoURL (${own})" || bad "fleet add record: $(pv "${VALS}") vs ${own}"

# 4. every other cluster gets an entry, a full https URL is kept, and a cluster added to the fleet needs no change to Apron
fleet "${PV}/dev/clusters.yaml" "  - name: hangar-stg
    zone: upper
    roles: [workloads]
    tenantsRepo: https://github.com/acme-stg/stg-tenants
    glidepath: {relaySecretName: cluster-hangar-stg-relay-token}"
rend >"${PV}/out" || bad "render with a third cluster failed: $(head -3 "${PV}/out")"
want="hangar-prod https://github.com/acme/gitops-cluster-hangar-prod-tenants.git
hangar-stg https://github.com/acme-stg/stg-tenants.git"
[ "$(pv "${VALS}")" = "${want}" ] && ok "a third cluster adds its entry; a full https tenantsRepo is kept (.git added)" || bad "third cluster: $(pv "${VALS}")"

# 5. a record with no tenantsRepo fails the render, naming the record (no guessed default: the gate would fail closed)
fleet "${PV}/dev/clusters.yaml" "  - name: hangar-stg
    zone: upper
    roles: [workloads]
    glidepath: {relaySecretName: cluster-hangar-stg-relay-token}"
out="$(rend)" && bad "a record with no tenantsRepo: accepted" \
  || { grep -q "fleet record hangar-stg (clusters.yaml): tenantsRepo is required" <<<"${out}" && ok "a record with no tenantsRepo is refused, naming it" || bad "no-tenantsRepo refusal: ${out}"; }
fleet "${PV}/dev/clusters.yaml" "  - name: hangar-stg
    zone: upper
    roles: [workloads]
    tenantsRepo: 'other/stg tenants'
    glidepath: {relaySecretName: cluster-hangar-stg-relay-token}"
out="$(rend)" && bad "a malformed tenantsRepo: accepted" \
  || { grep -q "tenantsRepo 'other/stg tenants' must be a repository name" <<<"${out}" && ok "a tenantsRepo that is neither a name nor an https URL is refused" || bad "malformed refusal: ${out}"; }

# 6. only the control plane reads the records: a workload cluster with a fleet file beside it renders as before
fleet "${PV}/prod/clusters.yaml" "  - name: hangar-stg
    zone: upper
    roles: [workloads]
    glidepath: {relaySecretName: cluster-hangar-stg-relay-token}"
out="$(python3 hack/render.py --cluster "${PV}/prod/cluster.yaml" 2>&1)" && [ ! -e "${PV}/prod/50-glidepath" ] \
  && ok "a workload cluster does not read the fleet's tenants repositories" || bad "workload cluster: ${out}"

# 7. apron check --fleet refuses a record with no tenantsRepo off the control plane, and not on it (the fleet file beside
# cluster.yaml is valid again, so the refusal is check.py's, not the resolve step's)
fleet "${PV}/dev/clusters.yaml"
fleet "${PV}/fleet-check.yaml" "  - name: hangar-stg
    zone: upper
    roles: [workloads]
    glidepath: {relaySecretName: cluster-hangar-stg-relay-token}"
sed -i.bak '/gitops-cluster-hangar-dev-tenants/d' "${PV}/fleet-check.yaml"; rm -f "${PV}/fleet-check.yaml.bak"
errs="$(python3 hack/check.py --cluster "${PV}/dev/cluster.yaml" --fleet "${PV}/fleet-check.yaml" 2>&1)"
grep -q "fleet file: hangar-stg: tenantsRepo is required" <<<"${errs}" && ok "apron check: refuses a non-control-plane record with no tenantsRepo" || bad "check did not refuse: ${errs}"
grep -q "fleet file: hangar-dev: tenantsRepo" <<<"${errs}" && bad "apron check: refused the control plane's record without tenantsRepo" || ok "apron check: the control plane's record needs no tenantsRepo"

# 8. apron check --fleet validates every record's tenantsRepo format, also when the cluster checked is a workload cluster (whose
# render never reads the records) and the fleet is a separate file
fleet "${PV}/fleet-bad.yaml" "  - name: hangar-stg
    zone: upper
    roles: [workloads]
    tenantsRepo: 'other/stg tenants'
    glidepath: {relaySecretName: cluster-hangar-stg-relay-token}"
errs="$(python3 hack/check.py --cluster "${PV}/prod/cluster.yaml" --fleet "${PV}/fleet-bad.yaml" 2>&1)" && bad "check --fleet on a workload cluster: a malformed tenantsRepo passed" \
  || { grep -q "fleet file: hangar-stg: tenantsRepo 'other/stg tenants' must be a repository name" <<<"${errs}" \
       && ok "apron check --fleet (workload cluster, separate file): refuses a malformed tenantsRepo" || bad "malformed check: ${errs}"; }

# 9. a tenants repository under another owner keeps that owner: fleet add writes the full URL, and the control plane renders the
# URL the cluster itself uses; one under the cluster's own owner is still written as a bare name
rm -f "${PV}/prod/clusters.yaml"
mkdir -p "${PV}/xo"; cp "${PV}/prod/cluster.yaml" "${PV}/xo/cluster.yaml"
printf 'tenantsRepo: https://github.com/other-owner/stg-tenants\n' >>"${PV}/xo/cluster.yaml"
own="$(python3 hack/render.py --cluster "${PV}/xo/cluster.yaml" --print-values | python3 -c 'import json,sys; print(json.load(sys.stdin)["tenantsRepoURL"])')"
fleet "${PV}/dev/clusters.yaml"
python3 hack/apron_fleet.py add --fleet "${PV}/dev/clusters.yaml" \
  --values-json "$(python3 hack/render.py --cluster "${PV}/xo/cluster.yaml" --print-values)" >/dev/null 2>&1 || bad "fleet add for a cross-owner tenants repo failed"
grep -q 'tenantsRepo: https://github.com/other-owner/stg-tenants$' "${PV}/dev/clusters.yaml" \
  && ok "fleet add keeps a tenants repo URL under another owner whole" || bad "fleet add record: $(grep tenantsRepo "${PV}/dev/clusters.yaml")"
rend >"${PV}/out" || bad "render with a cross-owner record failed: $(head -3 "${PV}/out")"
[ "${own}" = "https://github.com/other-owner/stg-tenants.git" ] && [ "$(pv "${VALS}")" = "hangar-prod ${own}" ] \
  && ok "the control plane renders the cross-owner URL the cluster itself uses (${own})" || bad "cross-owner render: $(pv "${VALS}") vs ${own}"
cp "${PV}/prod/cluster.yaml" "${PV}/xo/cluster.yaml"
printf 'tenantsRepo: https://github.com/acme/own-tenants.git\n' >>"${PV}/xo/cluster.yaml"
fleet "${PV}/dev/clusters.yaml"
python3 hack/apron_fleet.py add --fleet "${PV}/dev/clusters.yaml" \
  --values-json "$(python3 hack/render.py --cluster "${PV}/xo/cluster.yaml" --print-values)" >/dev/null 2>&1 || bad "fleet add for a same-owner URL failed"
grep -q 'tenantsRepo: own-tenants$' "${PV}/dev/clusters.yaml" && ok "fleet add writes a same-owner URL as its bare name" \
  || bad "same-owner record: $(grep tenantsRepo "${PV}/dev/clusters.yaml")"

# 10. a cluster whose repos are on another SCM host than the fleet's: fleet add keeps the full URL (a bare name would be rebuilt
# under the fleet's host, another repository), so the control plane renders exactly the repository the cluster uses
fleet "${PV}/dev/clusters.yaml"
python3 hack/render.py --cluster "${PV}/prod/cluster.yaml" --print-values \
  | python3 -c 'import json,sys; v=json.load(sys.stdin); v["scm"]["host"]="git.example.com"; v["tenantsRepo"]="prod-tenants"; print(json.dumps(v))' >"${PV}/otherhost.json"
python3 hack/apron_fleet.py add --fleet "${PV}/dev/clusters.yaml" --values-json "$(cat "${PV}/otherhost.json")" >/dev/null 2>&1 || bad "fleet add for a cluster on another host failed"
grep -q 'tenantsRepo: https://git.example.com/acme/prod-tenants$' "${PV}/dev/clusters.yaml" \
  && ok "fleet add keeps the full URL for a cluster whose repos are on another host than the fleet's" || bad "other-host record: $(grep tenantsRepo "${PV}/dev/clusters.yaml")"
rend >"${PV}/out" || bad "render with an other-host record failed: $(head -3 "${PV}/out")"
[ "$(pv "${VALS}")" = "hangar-prod https://git.example.com/acme/prod-tenants.git" ] \
  && ok "the control plane renders the other host's repository, not one under its own host" || bad "other-host render: $(pv "${VALS}")"

# 11. a bare name resolves under the fleet's scm.host (default github.com), never the control plane's own host
fleet "${PV}/dev/clusters.yaml"
sed -i.bak 's#^scm: {owner: acme}$#scm: {owner: acme, host: git.example.com}#' "${PV}/dev/clusters.yaml"; rm -f "${PV}/dev/clusters.yaml.bak"
rend >"${PV}/out" || bad "render with a fleet scm.host failed: $(head -3 "${PV}/out")"
[ "$(pv "${VALS}")" = "hangar-prod https://git.example.com/acme/gitops-cluster-hangar-prod-tenants.git" ] \
  && ok "a bare tenantsRepo resolves under the fleet's scm.host" || bad "fleet host render: $(pv "${VALS}")"
python3 hack/apron_fleet.py add --fleet "${PV}/dev/clusters.yaml" \
  --values-json "$(python3 hack/render.py --cluster "${PV}/prod/cluster.yaml" --print-values)" >/dev/null 2>&1 || bad "fleet add into a git.example.com fleet failed"
grep -q 'tenantsRepo: https://github.com/acme/gitops-cluster-hangar-prod-tenants$' "${PV}/dev/clusters.yaml" \
  && ok "fleet add into a fleet on another host writes a github.com cluster's full URL" || bad "fleet-host record: $(grep tenantsRepo "${PV}/dev/clusters.yaml")"
fleet "${PV}/fleet-host.yaml"
sed -i.bak 's#^scm: {owner: acme}$#scm: {owner: acme, host: "not a host"}#' "${PV}/fleet-host.yaml"; rm -f "${PV}/fleet-host.yaml.bak"
fleet "${PV}/dev/clusters.yaml"
errs="$(python3 hack/check.py --cluster "${PV}/dev/cluster.yaml" --fleet "${PV}/fleet-host.yaml" 2>&1)"
grep -q "fleet file: scm.host 'not a host' must be a host name" <<<"${errs}" && ok "apron check --fleet refuses a malformed fleet scm.host" || bad "fleet host check: ${errs}"

# 12. apron fleet add into the hub's own clusters.yaml names the render that carries the record into policyValidation.clusters
fleet "${PV}/dev/clusters.yaml"
out="$(./apron fleet add --from "${PV}/prod" --fleet "${PV}/dev/clusters.yaml" 2>&1)" || bad "apron fleet add failed: ${out}"
grep -q "next: apron render --out .*policy-validation-tenants/dev, then commit clusters.yaml and the rendered files in one PR" <<<"${out}" \
  && ok "apron fleet add prints the hub render step" || bad "no render step: ${out}"
out="$(./apron fleet add --from "${PV}/prod" --fleet "${PV}/elsewhere.yaml" 2>&1)" || bad "apron fleet add (no hub beside) failed: ${out}"
grep -q "next: apron render" <<<"${out}" && bad "render step printed for a fleet file with no cluster.yaml beside it" || ok "no render step for a fleet file outside a cluster repo"

# 13. the fleet's scm.host is a DNS name label by label (RFC 1123, apronlib.HOSTNAME), and so is the host of a full tenantsRepo URL
fleet "${PV}/dev/clusters.yaml"
host_check() { # host_check HOST: apron check --fleet's output for a fleet with scm.host HOST
  fleet "${PV}/fleet-host.yaml"
  sed -i.bak "s#^scm: {owner: acme}\$#scm: {owner: acme, host: \"$1\"}#" "${PV}/fleet-host.yaml"; rm -f "${PV}/fleet-host.yaml.bak"
  python3 hack/check.py --cluster "${PV}/dev/cluster.yaml" --fleet "${PV}/fleet-host.yaml" 2>&1 || true  # its output, refusal or not (pipefail)
}
for h in git..example.com -git.example.com git-.example.com git.-example.com git.example-.com .git.example.com 'git_x.example.com' ''; do
  out="$(host_check "${h}")"
  grep -q "fleet file: scm.host '${h}' must be a host name" <<<"${out}" && ok "fleet scm.host '${h}' is refused" || bad "fleet scm.host '${h}' accepted: ${out}"
done
for h in git.example.com github.com ghe-1.corp.example.com; do
  out="$(host_check "${h}")"; grep -q "scm.host" <<<"${out}" && bad "fleet scm.host ${h} refused: ${out}" || ok "fleet scm.host ${h} is accepted"
done
for u in https://git..example.com/acme/x https://-git.example.com/acme/x https://git-.example.com/acme/x; do
  fleet "${PV}/fleet-url.yaml" "  - name: hangar-stg
    zone: upper
    roles: [workloads]
    tenantsRepo: ${u}
    glidepath: {relaySecretName: cluster-hangar-stg-relay-token}"
  out="$(python3 hack/check.py --cluster "${PV}/dev/cluster.yaml" --fleet "${PV}/fleet-url.yaml" 2>&1)"
  grep -q "hangar-stg: tenantsRepo '${u}' must be" <<<"${out}" && ok "a tenantsRepo URL with host ${u#https://} is refused" || bad "tenantsRepo URL ${u} accepted: ${out}"
done
fleet "${PV}/fleet-url.yaml" "  - name: hangar-stg
    zone: upper
    roles: [workloads]
    tenantsRepo: https://git.example.com/acme/stg-tenants
    glidepath: {relaySecretName: cluster-hangar-stg-relay-token}"
out="$(python3 hack/check.py --cluster "${PV}/dev/cluster.yaml" --fleet "${PV}/fleet-url.yaml" 2>&1)" && ! grep -q "tenantsRepo" <<<"${out}" \
  && ok "a tenantsRepo URL on git.example.com is accepted (check passes)" || bad "a tenantsRepo URL on git.example.com refused: ${out}"

# 14. the control plane's render refuses a malformed fleet scm.host itself (apron render runs check.py without the fleet file, so
# only fleet_tenants_repos stands between it and a malformed tenantsRepoURL); an absent host is still github.com
for h in git..example.com -git.example.com 'git_x.example.com'; do
  fleet "${PV}/dev/clusters.yaml"
  sed -i.bak "s#^scm: {owner: acme}\$#scm: {owner: acme, host: \"${h}\"}#" "${PV}/dev/clusters.yaml"; rm -f "${PV}/dev/clusters.yaml.bak"
  out="$(rend)" && bad "render with fleet scm.host '${h}': accepted, rendered $(pv "${VALS}")" \
    || { grep -q "clusters.yaml: scm.host '${h}' must be a host name" <<<"${out}" && ok "the hub render refuses fleet scm.host '${h}'" || bad "render refusal for '${h}': ${out}"; }
done
fleet "${PV}/dev/clusters.yaml"
rend >"${PV}/out" && [ "$(pv "${VALS}")" = "hangar-prod https://github.com/acme/gitops-cluster-hangar-prod-tenants.git" ] \
  && ok "with no fleet scm.host the render still resolves bare names under github.com" || bad "absent host: $(pv "${VALS}") $(head -3 "${PV}/out")"
# and apron fleet add will not write a record into a fleet whose scm.host is malformed
fleet "${PV}/fleet-badhost.yaml"
sed -i.bak 's#^scm: {owner: acme}$#scm: {owner: acme, host: "git..example.com"}#' "${PV}/fleet-badhost.yaml"; rm -f "${PV}/fleet-badhost.yaml.bak"
out="$(python3 hack/apron_fleet.py add --fleet "${PV}/fleet-badhost.yaml" --values-json "$(python3 hack/render.py --cluster "${PV}/prod/cluster.yaml" --print-values)" 2>&1)" \
  && bad "fleet add into a fleet with a malformed scm.host: accepted" \
  || { grep -q "clusters.yaml: scm.host 'git..example.com' must be a host name" <<<"${out}" && ok "fleet add refuses a fleet with a malformed scm.host" || bad "fleet add refusal: ${out}"; }
