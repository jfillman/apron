# tests/cases/92-registry-pull-key.sh (see tests/run.sh)
# group: render
# secs: 8
# registries.pullCredentialKey: Glidepath gives this pull-only registry credential to every managed namespace but the pipeline ones.
RPV=50-glidepath/glidepath-control-plane/values.yaml
rpk() { # <dir> [--set ...]
  local d="$1"; shift
  new "${TMP}/${d}" dev hangar-dev kiac --repo-url https://github.com/acme/gitops-cluster-hangar-dev --scm-owner acme --tower-cluster hangar-prod "$@"
}
rpk rpk-none
render_ok "${TMP}/rpk-none" "no pullCredentialKey"
if grep -q 'registryCredentials' "${TMP}/rpk-none/${RPV}"; then bad "no pullCredentialKey: rendered"; else ok "no pullCredentialKey: the values have no registryCredentials"; fi
rpk rpk-on --set versions.glidepath=main --set registries.pullCredentialKey=registry-pull-dockerconfigjson
render_ok "${TMP}/rpk-on" "pullCredentialKey"
has "${TMP}/rpk-on/${RPV}" '^  pullKey: "registry-pull-dockerconfigjson"$' "pullCredentialKey: the control plane gets the key"
rpk_refused() { # <dir> <text in the error> <what>
  out="$(python3 hack/render.py --cluster "${TMP}/$1/cluster.yaml" 2>&1)" && bad "$3 rendered" \
    || { grep -q "$2" <<<"${out}" && ok "$3 is refused" || bad "$3: ${out}"; }
}
rpk rpk-old --set versions.glidepath=v0.1.0 --set registries.pullCredentialKey=registry-pull-dockerconfigjson
rpk_refused rpk-old 'needs a Glidepath that has' "pullCredentialKey on Glidepath v0.1.0"
rpk rpk-push --set versions.glidepath=main --set registries.pullCredentialKey=registry-credentials-dockerconfigjson
rpk_refused rpk-push 'credential that can push' "the push credential as pullCredentialKey"
