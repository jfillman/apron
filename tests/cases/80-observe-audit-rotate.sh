# tests/cases/80-observe-audit-rotate.sh (see tests/run.sh)
# group: policy
# secs: 25
echo "== 80. hack/observe-audit.sh install restarts the API server when only the audit files changed (a rotation); verify fails on TLS handshake errors (GATE-2; fake kubectl + fake node, no cluster)"
if [ "${HAVE_YAML}" != true ] || ! command -v openssl >/dev/null 2>&1; then
  ok "observe-audit rotate: skipped without PyYAML and openssl"
else
OA80="${TMP}/oa80"; mkdir -p "${OA80}/bin" "${OA80}/state" "${OA80}/node/etc/kubernetes/manifests" "${OA80}/node/etc/kubernetes/hangar-backup"
# The fake node: a directory standing in for the node's filesystem. Every absolute path argument is rewritten under it. Mutating
# commands are logged to $OA_STATE/nodelog, so a test can tell whether the manifest was swapped (which restarts the API server).
cat >"${OA80}/bin/node" <<'SH'
#!/usr/bin/env bash
cmd="$1"; shift
args=(); for a in "$@"; do case "${a}" in /*) args+=("${NODE_ROOT}${a}") ;; *) args+=("${a}") ;; esac; done
case "${cmd}" in
  cat) cat "${args[@]}" ;;
  curl) if [ -f "${OA_STATE}/nocurl" ]; then printf '000'; else printf '405'; fi ;;
  tee) echo "tee $*" >>"${OA_STATE}/nodelog"; tee "${args[@]}" ;;
  *) echo "${cmd} $*" >>"${OA_STATE}/nodelog"; "${cmd}" "${args[@]}" ;;
esac
SH
# The fake API server: what kubectl reports about the "running" kube-apiserver is read from the node's manifest, so a swap is a restart.
cat >"${OA80}/bin/kubectl" <<'SH'
#!/usr/bin/env bash
args=" $* "
manifest="${NODE_ROOT}/etc/kubernetes/manifests/kube-apiserver.yaml"
case "${args}" in
  *" get nodes "*) printf '10.0.0.2' ;;
  *" get --raw /readyz "*) echo ok ;;
  *"jsonpath={.items[0].spec.containers[0].command}"*)
    python3 -c 'import sys,json,yaml;print(json.dumps(yaml.safe_load(open(sys.argv[1]))["spec"]["containers"][0]["command"]))' "${manifest}" ;;
  *"annotations.hangar"*)
    if [ -f "${OA_STATE}/stuck" ]; then printf 'stuck'; exit 0; fi   # the pod never reports the new hash: a restart that does not happen
    python3 -c 'import sys,yaml;print(((yaml.safe_load(open(sys.argv[1])).get("metadata") or {}).get("annotations") or {}).get("hangar.io/audit-files",""),end="")' "${manifest}" ;;
  *" get svc "*) printf '10.96.0.50' ;;
  *" get deploy "*) printf '1' ;;
  *" create configmap "*) if [ -f "${OA_STATE}/cmfail" ]; then echo "Error from server (Forbidden): configmaps is forbidden" >&2; exit 1; fi ;;
  *" apply "*) cat >/dev/null ;;
  *" logs "*) cat "${OA_STATE}/log" ;;
  *) echo "unexpected kubectl $*" >&2; exit 1 ;;
esac
SH
chmod +x "${OA80}/bin/node" "${OA80}/bin/kubectl"
cat >"${OA80}/node/etc/kubernetes/manifests/kube-apiserver.yaml" <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: kube-apiserver
  namespace: kube-system
spec:
  containers:
    - name: kube-apiserver
      command:
        - kube-apiserver
        - --advertise-address=10.0.0.2
EOF
mkdir_set() { # mkdir_set DIR POLICYLINE: one prepare-shaped directory with a fresh client certificate
  local d="$1"; mkdir -p "${d}"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 90 -subj "/CN=t" -keyout "${d}/apiserver-audit-client.key" -out "${d}/apiserver-audit-client.crt" 2>/dev/null
  printf 'kind: Policy\n# %s\n' "$2" >"${d}/audit-policy.yaml"
  printf 'apiVersion: v1\nkind: Config\n' >"${d}/webhook.kubeconfig"
  cp "${d}/apiserver-audit-client.crt" "${d}/collector-server-ca.crt"
  printf '10.96.0.50\n' >"${d}/service-ip"
}
mkdir_set "${OA80}/dirA" a
mkdir_set "${OA80}/dirB" b
oa80() { # oa80 SUBCOMMAND [flags]: runs the script against the fake node; output in OA80_OUT, status in OA80_RC
  local sub="$1"; shift
  OA80_OUT="$(PATH="${OA80}/bin:${PATH}" NODE_ROOT="${OA80}/node" OA_STATE="${OA80}/state" WAIT_SECONDS=20 SETTLE_SECONDS=0 \
    bash hack/observe-audit.sh "${sub}" --context t --node-exec "${OA80}/bin/node" "$@" 2>&1)"; OA80_RC=$?
}
swaps() { grep -c 'mv .*kube-apiserver.yaml.staged .*kube-apiserver.yaml$' "${OA80}/state/nodelog" 2>/dev/null || true; }
expect() { # expect NAME RC PATTERN
  [ "${OA80_RC}" -eq "$2" ] || { bad "$1: exit ${OA80_RC}, want $2: ${OA80_OUT}"; return; }
  grep -qE -- "$3" <<<"${OA80_OUT}" && ok "$1" || bad "$1: output lacks $3: ${OA80_OUT}"
}
: >"${OA80}/state/nodelog"

# First install: flags absent, so the manifest changes and is swapped once.
oa80 install --dir "${OA80}/dirA"
expect "first install adds the flags and restarts" 0 "API server is ready with the audit flags"
[ "$(swaps)" = 1 ] && ok "first install swaps the manifest once" || bad "first install: $(swaps) manifest swaps, want 1"

# Same files again: nothing changed, nothing restarts.
oa80 install --dir "${OA80}/dirA"
expect "install with unchanged files is a no-op" 0 "no restart"
[ "$(swaps)" = 1 ] && ok "no manifest swap when nothing changed" || bad "unchanged install swapped the manifest: $(swaps) swaps, want 1"

# Rotation: new client certificate, same flags. A dry run reports the restart and writes nothing.
cp "${OA80}/node/etc/kubernetes/manifests/kube-apiserver.yaml" "${OA80}/before.yaml"
oa80 install --dir "${OA80}/dirB" --dry-run
expect "dry run on a rotation says the API server will restart and why" 0 "will restart: audit files changed on the node: .*apiserver-audit-client.crt.*already carries the flags"
cmp -s "${OA80}/before.yaml" "${OA80}/node/etc/kubernetes/manifests/kube-apiserver.yaml" && [ "$(swaps)" = 1 ] \
  && ok "dry run on a rotation wrote nothing" || bad "dry run changed the manifest or swapped it"
oa80 install --dir "${OA80}/dirA" --dry-run
expect "dry run with unchanged files says nothing to restart" 0 "nothing to restart"

# The rotation itself: the flags are unchanged, the files differ, the manifest is swapped and the pod restarted with the new hash.
oa80 install --dir "${OA80}/dirB"
expect "rotation restarts the API server although the flags were already there" 0 "will restart: audit files changed"
expect "rotation waits for the API server to come back with the flags" 0 "API server is ready with the audit flags"
[ "$(swaps)" = 2 ] && ok "rotation swaps the manifest" || bad "rotation: $(swaps) swaps, want 2"
grep -q 'cp .*kube-apiserver.yaml .*hangar-backup/kube-apiserver.yaml\.' "${OA80}/state/nodelog" && ok "rotation backs up the manifest first" || bad "no manifest backup in the node log"
cmp -s "${OA80}/dirB/apiserver-audit-client.key" "${OA80}/node/etc/kubernetes/audit/apiserver-audit-client.key" && ok "rotation installed the new client key" || bad "node still has the old client key"
oa80 install --dir "${OA80}/dirB"
expect "install again after the rotation is a no-op" 0 "no restart"
[ "$(swaps)" = 2 ] && ok "no further swap" || bad "repeat install swapped the manifest: $(swaps) swaps, want 2"

# Only the policy changed: still a restart.
printf '# changed\n' >>"${OA80}/dirB/audit-policy.yaml"
oa80 install --dir "${OA80}/dirB"
expect "a changed policy alone restarts the API server" 0 "files changed on the node: audit-policy.yaml$|files changed on the node: audit-policy.yaml\b"

# The load guard stays ahead of any restart.
printf '9.99 1 1 1/1 1\n' >"${OA80}/node/proc-loadavg"; mkdir -p "${OA80}/node/proc"; cp "${OA80}/node/proc-loadavg" "${OA80}/node/proc/loadavg"
printf '# again\n' >>"${OA80}/dirB/audit-policy.yaml"
n="$(swaps)"
oa80 install --dir "${OA80}/dirB" --max-load 3
expect "the load guard stops a rotation restart" 1 "node load is 9.99"
[ "$(swaps)" = "${n}" ] && ok "no swap when the load guard stops it" || bad "swapped despite load"

# The node cannot reach the collector with the new files: they are put back, so a retry still sees them as changed.
cp "${OA80}/node/etc/kubernetes/audit/audit-policy.yaml" "${OA80}/policy.before"
cp "${OA80}/node/etc/kubernetes/manifests/kube-apiserver.yaml" "${OA80}/manifest.before"
printf '# mtls\n' >>"${OA80}/dirB/audit-policy.yaml"
touch "${OA80}/state/nocurl"
oa80 install --dir "${OA80}/dirB"
expect "a failed mTLS probe stops the install" 1 "could not complete mTLS"
cmp -s "${OA80}/policy.before" "${OA80}/node/etc/kubernetes/audit/audit-policy.yaml" && ok "a failed mTLS probe puts the node's audit files back" || bad "node kept the new policy after the mTLS failure"
cmp -s "${OA80}/manifest.before" "${OA80}/node/etc/kubernetes/manifests/kube-apiserver.yaml" && ok "the manifest was not touched" || bad "manifest changed after the mTLS failure"
rm "${OA80}/state/nocurl"
oa80 install --dir "${OA80}/dirB"
expect "the retry after the mTLS failure restarts the API server" 0 "API server is ready with the audit flags"
grep -q "will restart: audit files changed" <<<"${OA80_OUT}" && grep -q "API server is ready with the audit flags" <<<"${OA80_OUT}" && ok "the retry saw the files as changed and waited for the restart" || bad "retry did not restart: ${OA80_OUT}"
oa80 install --dir "${OA80}/dirB"
expect "and after it the next install is a no-op" 0 "no restart"

# The audit-policy ConfigMap apply fails after the files are on the node: they are put back, and the retry still restarts.
cp "${OA80}/node/etc/kubernetes/audit/audit-policy.yaml" "${OA80}/policy.before"
cp "${OA80}/node/etc/kubernetes/manifests/kube-apiserver.yaml" "${OA80}/manifest.before"
printf '# configmap\n' >>"${OA80}/dirB/audit-policy.yaml"
touch "${OA80}/state/cmfail"
oa80 install --dir "${OA80}/dirB"
expect "a failed ConfigMap apply stops the install" 1 "Forbidden"
cmp -s "${OA80}/policy.before" "${OA80}/node/etc/kubernetes/audit/audit-policy.yaml" && ok "a failed ConfigMap apply puts the node's audit files back" || bad "node kept the new policy after the ConfigMap failure"
cmp -s "${OA80}/manifest.before" "${OA80}/node/etc/kubernetes/manifests/kube-apiserver.yaml" && ok "the manifest was not touched by the ConfigMap failure" || bad "manifest changed after the ConfigMap failure"
rm "${OA80}/state/cmfail"
n="$(swaps)"
oa80 install --dir "${OA80}/dirB"
expect "the retry after the ConfigMap failure restarts the API server" 0 "will restart: audit files changed"
[ "$(swaps)" = "$((n + 1))" ] && ok "the retry swapped the manifest" || bad "retry after the ConfigMap failure did not swap: $(swaps) swaps, had ${n}"

# A restart that never comes: the old manifest is put back, and the old audit files with it.
printf '# once more\n' >>"${OA80}/dirB/audit-policy.yaml"
cp "${OA80}/node/etc/kubernetes/audit/audit-policy.yaml" "${OA80}/policy.before"
touch "${OA80}/state/stuck"
OA80_OUT="$(PATH="${OA80}/bin:${PATH}" NODE_ROOT="${OA80}/node" OA_STATE="${OA80}/state" WAIT_SECONDS=2 SETTLE_SECONDS=0 \
  bash hack/observe-audit.sh install --context t --node-exec "${OA80}/bin/node" --dir "${OA80}/dirB" 2>&1)"; OA80_RC=$?
expect "a rotation restart that never reports the new hash is rolled back" 1 "change rolled back"
cmp -s "${OA80}/policy.before" "${OA80}/node/etc/kubernetes/audit/audit-policy.yaml" && ok "the rollback also puts the old audit files back" || bad "node kept the new policy after the rollback"

# --- verify -----------------------------------------------------------------------------------------------------------
rm "${OA80}/state/stuck"
printf '2026/12/24 04:30:30 audit batch accepted\n' >"${OA80}/state/log"
oa80 verify
expect "verify passes on a clean collector log" 0 "no TLS handshake failure"
printf '2026/12/24 04:30:34 http: TLS handshake error from 10.0.0.2:5: remote error: tls: bad certificate\n2026/12/24 04:30:36 http: TLS handshake error from 10.0.0.2:6: remote error: tls: bad certificate\n2026/12/24 04:30:39 http: TLS handshake error from 10.0.0.2:7: remote error: tls: unknown certificate authority\n' >>"${OA80}/state/log"
oa80 verify
expect "verify fails on TLS handshake errors and counts them" 1 "3 TLS handshake failure"
printf '2026/12/24 04:30:34 http: TLS handshake error from 10.0.0.2:5: tls: failed to verify client certificate: x509: certificate signed by unknown authority\n' >"${OA80}/state/log"
oa80 verify
expect "verify fails on x509 client certificate rejections" 1 "1 TLS handshake failure"
printf "2026/12/24 04:30:34 http: TLS handshake error from 10.0.0.2:5: tls: client didn't provide a certificate\\n" >"${OA80}/state/log"
oa80 verify
expect "verify fails when the client sent no certificate" 1 "1 TLS handshake failure"
printf '2026/12/24 04:30:34 http: TLS handshake error from 10.0.0.9:5: EOF\n' >"${OA80}/state/log"
oa80 verify
expect "verify ignores handshake errors that are not certificate failures (a plain probe closing)" 0 "no TLS handshake failure"
fi
