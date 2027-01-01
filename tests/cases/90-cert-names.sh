# tests/cases/90-cert-names.sh (see tests/run.sh)
# group: policy
# secs: 45
# needs: lab
echo "== 5. policy (30-policy/cert-names: what a tenant namespace may ask cert-manager for; admission needs KUBEBUILDER_ASSETS)"
CNF=30-policy/cert-names/policies.yaml
for CL in dev prod; do
  [ "$(grep -c '^  validationActions: \[Warn, Audit\]$' "${LAB}/${CL}/${CNF}")" = 4 ] && ok "cert names (${CL} default): four bindings, Warn and Audit" || bad "cert names (${CL} default): ${CNF}"
done
CN="${TMP}/cert-names"
for MODE in deny off; do
  new "${CN}/${MODE}" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod --set "admission.certificateNames=${MODE}"
  render_ok "${CN}/${MODE}" "certificateNames ${MODE}"
done
[ "$(grep -c '^  validationActions: \[Deny\]$' "${CN}/deny/${CNF}")" = 4 ] && ok "cert names deny: four bindings, Deny" || bad "cert names deny: bindings"
[ ! -e "${CN}/off/30-policy/cert-names" ] && ok "cert names off: nothing rendered" || bad "cert names off: rendered"
new "${CN}/bad" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod --set admission.certificateNames=audit
BADERR="$(python3 hack/render.py --cluster "${CN}/bad/cluster.yaml" 2>&1 >/dev/null)"; BADRC=$?
if [ "${BADRC}" -ne 0 ] && grep -qF "admission.certificateNames is warn, deny or off" <<<"${BADERR}"; then ok "cert names: another mode is refused"; else bad "cert names: bad mode: rc=${BADRC} ${BADERR}"; fi
if out="$(python3 tests/policy/test_cert_names.py "${CN}/deny/${CNF}" 2>&1)"; then
  ok "cert names, admission: $(tail -1 <<<"${out}")"
else
  bad "cert names, admission: $(grep -A1 -E 'FAIL|Error|error' <<<"${out}" | head -8)"
fi
