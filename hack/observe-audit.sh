#!/usr/bin/env bash
# hack/observe-audit.sh
#
# Turn on the kube-apiserver audit webhook that feeds Clearance's Kubernetes audit collector (clearance
# docs/observe-k8s-runbook.md explains the what and why). API-server flags and node files, so none of it can be an
# Argo CD Application; this is the same shape as hack/cluster-identity.sh.
#
#   prepare  --dir DIR --service-ip IP --namespaces a,b --clearance-src REPO --clearance-ref TAG
#            On this machine only: make the two CAs and two certificates in DIR (keys 0600, never printed), render the
#            audit policy from the Clearance source at TAG, hold it to `policy check`, write webhook.kubeconfig.
#   secret   --context CTX --dir DIR
#            Create or replace the collector's TLS Secret. Restart the collector afterwards if it was already running.
#   install  --context CTX --node-exec "CMD" --dir DIR [--max-load N] [--dry-run]
#            Live cluster: check the node is CTX's, the collector is up and reachable from the node with the real
#            client certificate, then install the files and flags. Backs up the manifest, waits, rolls back on failure.
#            The API server reads the audit files only at startup: when any installed file differs from the one already on
#            the node (a rotation), install restarts it even though the flags are unchanged, by stamping a hash of the
#            files into the manifest (annotation hangar.io/audit-files). --dry-run says whether it would restart and why.
#   verify   --context CTX
#            API server ready, flags live, no batch refused, no TLS handshake failure in the collector's log (a client or CA
#            mismatch after a rotation). It cannot see delivery: the collector logs no line per
#            batch. Delivery is the k8s-audit-webhook source in the core's GET /v1/coverage.
#   check    --context CTX [--policy FILE]
#            Read-only. Every namespace labelled protected (clearance.hangar.io/protected) must have all five write verbs
#            (create, update, patch, delete, deletecollection) recorded at RequestResponse, with ResponseComplete kept, by the installed
#            policy (the kube-system/audit-policy ConfigMap that install mirrors); fails naming each one that is not. --policy FILE checks a rendered file instead of the installed
#            policy (prepare's DIR/audit-policy.yaml, before install).
#   rollback --context CTX --node-exec "CMD"
#            Take the audit flags and mount back out of the manifest. The files stay on the node.
#
# --node-exec is the command prefix that runs one command inside the control-plane node, with stdin, e.g.
#   "container exec -i <name>-control-plane"                          (kiac)
#   "ssh <host> /opt/podman/bin/podman exec -i <name>-control-plane"  (kind on another machine)
#   "docker exec -i <name>-control-plane"                             (kind)
#
# The node's filesystem survives node restarts. A recreated cluster loses this: run install again.

set -euo pipefail

log()  { echo -e "\n\033[1;36m==> $*\033[0m"; }
ok()   { echo -e "  \033[1;32mok\033[0m $*"; }
warn() { echo -e "\033[1;33mwarning: $*\033[0m" >&2; }
die()  { echo -e "\033[1;31merror: $*\033[0m" >&2; exit 1; }
require() { command -v "$1" >/dev/null 2>&1 || die "'$1' is required but not installed."; }

NS="clearance-system"
SERVICE="clearance-observe-k8s"
TLS_SECRET="clearance-observe-k8s-tls"
PORT="8443"
MANIFEST="/etc/kubernetes/manifests/kube-apiserver.yaml"
AUDIT_DIR="/etc/kubernetes/audit"
BACKUP_DIR="/etc/kubernetes/hangar-backup"
VOLUME="hangar-audit"
WANT_FLAG="--audit-webhook-config-file=${AUDIT_DIR}/webhook.kubeconfig"
WAIT_SECONDS="${WAIT_SECONDS:-240}"
SETTLE_SECONDS="${SETTLE_SECONDS:-10}"
# Stamped into the manifest: a hash of the audit files. The API server reads them only at startup, so a changed hash (a
# changed manifest) is what makes the kubelet restart it when only the files changed.
ANNOTATION="hangar.io/audit-files"
LEAF_DAYS="365"
CA_DAYS="825"

CMD="${1:-}"; [ -n "${CMD}" ] || die "usage: $0 prepare|secret|install|verify|check|rollback [flags] (see the header)"
shift

DIR=""; SERVICE_IP=""; NAMESPACES=""; SRC=""; REF=""; CONTEXT=""; NODE_EXEC=""; MAX_LOAD=""; POLICY=""; DRY_RUN=false
while [ $# -gt 0 ]; do
  case "$1" in
    --dir) DIR="$2"; shift 2 ;;
    --service-ip) SERVICE_IP="$2"; shift 2 ;;
    --namespaces) NAMESPACES="$2"; shift 2 ;;
    --clearance-src) SRC="$2"; shift 2 ;;
    --clearance-ref) REF="$2"; shift 2 ;;
    --context) CONTEXT="$2"; shift 2 ;;
    --node-exec) NODE_EXEC="$2"; shift 2 ;;
    --max-load) MAX_LOAD="$2"; shift 2 ;;
    --policy) POLICY="$2"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    *) die "unknown flag $1" ;;
  esac
done

need() { [ -n "${!1}" ] || die "--$2 is required for $CMD"; }

python_yaml() {
  require python3
  python3 -c 'import yaml' 2>/dev/null || die "python3 with PyYAML is required (pip install pyyaml)."
}

TMP="$(mktemp -d)"
# While AUDIT_ARMED is 1 the new audit files are on the node and the manifest has not been swapped: any exit then (a failed command
# under set -e, a die, a signal) puts the old files back, so a retry still sees them as changed.
AUDIT_ARMED=0
on_exit() {
  if [ "${AUDIT_ARMED}" = 1 ]; then AUDIT_ARMED=0; audit_restore || true; fi
  rm -r "${TMP}"
}
trap on_exit EXIT

kc() { kubectl --context "${CONTEXT}" "$@"; }

# --- node helpers (see hack/cluster-identity.sh for why stdin is /dev/null) -------------------------------------------
node_exec() { local -a pre; read -r -a pre <<<"${NODE_EXEC}"; "${pre[@]}" "$@"; }
node() { node_exec "$@" </dev/null; }
node_write() { node_exec tee "$2" <"$1" >/dev/null; }   # node_write LOCALFILE NODEPATH

# The key's mode is set before any of its bytes arrive.
node_write_private() { node touch "$2"; node chmod 600 "$2"; node_write "$1" "$2"; }

apiserver_ready() { kc get --raw /readyz >/dev/null 2>&1; }
apiserver_command() {
  kc -n kube-system get pod -l component=kube-apiserver -o jsonpath='{.items[0].spec.containers[0].command}' 2>/dev/null || true
}

apiserver_annotation() {
  kc -n kube-system get pod -l component=kube-apiserver \
    -o jsonpath='{.items[0].metadata.annotations.hangar\.io/audit-files}' 2>/dev/null
}

# wait_for_flag present|absent|annot|notannot [HASH]
#   present: ready with the audit flags.  absent: ready without them.
#   annot HASH: ready with the flags and the pod carrying that hash, i.e. restarted from the new manifest.
#   notannot HASH: ready and the pod no longer carries that hash, i.e. restarted from the restored manifest.
wait_for_flag() {
  local mode="$1" want="${2:-}" deadline=$((SECONDS + WAIT_SECONDS)) cmdline have
  sleep "${SETTLE_SECONDS}"
  while [ ${SECONDS} -lt ${deadline} ]; do
    if apiserver_ready; then
      cmdline="$(apiserver_command)"
      if [ -n "${cmdline}" ]; then
        case "${mode}" in
          present) grep -qF -- "${WANT_FLAG}" <<<"${cmdline}" && return 0 ;;
          absent) grep -qF -- "${WANT_FLAG}" <<<"${cmdline}" || return 0 ;;
          # A failed lookup is not "no annotation": keep polling.
          annot) have="$(apiserver_annotation)" && grep -qF -- "${WANT_FLAG}" <<<"${cmdline}" && [ "${have}" = "${want}" ] && return 0 ;;
          notannot) have="$(apiserver_annotation)" && [ "${have}" != "${want}" ] && return 0 ;;
        esac
      fi
    fi
    sleep 5
  done
  return 1
}

# Replace the manifest in one rename, so the kubelet can never read half of it.
swap_manifest() {
  local src="$1" staged="${BACKUP_DIR}/kube-apiserver.yaml.staged"
  node_write "${src}" "${staged}"
  node mv "${staged}" "${MANIFEST}"
}

# apply_manifest NEWFILE [HASH]: with HASH the manifest already carried the flags, so success is the pod restarting
# with that hash (the flags alone were true before the change). Without it, success is the flags appearing.
apply_manifest() {
  local new="$1" hash="${2:-}" stamp backup
  check_load   # again, just before the restart: the first sample was taken before the files, the probe and the ConfigMap
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  backup="${BACKUP_DIR}/kube-apiserver.yaml.${stamp}"
  node mkdir -p "${BACKUP_DIR}"
  node cp "${MANIFEST}" "${backup}"
  ok "backup: ${backup}"
  AUDIT_ARMED=0   # from here this function owns the rollback (manifest and files)
  trap - INT TERM
  swap_manifest "${new}"
  echo "  manifest written; waiting up to ${WAIT_SECONDS}s for the API server to restart with the audit flags"
  if { [ -z "${hash}" ] && wait_for_flag present; } || { [ -n "${hash}" ] && wait_for_flag annot "${hash}"; }; then
    ok "API server is ready with the audit flags"
    return 0
  fi
  warn "API server not ready with the audit flags after ${WAIT_SECONDS}s - restoring the backup"
  audit_restore
  node cp "${backup}" "${BACKUP_DIR}/kube-apiserver.yaml.staged"
  node mv "${BACKUP_DIR}/kube-apiserver.yaml.staged" "${MANIFEST}"
  { if [ -z "${hash}" ]; then WAIT_SECONDS=300 wait_for_flag absent; else WAIT_SECONDS=300 wait_for_flag notannot "${hash}"; fi; } \
    && echo "  restored; the API server is back on the old manifest" \
    || warn "the API server is not back yet either: check the node (crictl ps -a; the kubelet log)"
  die "change rolled back"
}

# Before the new audit files are written: keep the ones on the node, and note which do not exist yet. audit_restore puts the node
# back as it was, so a failed install leaves neither a half-new file set for the next API server start nor a retry that sees
# "nothing changed".
AUDIT_BAK=""
audit_backup() {
  AUDIT_BAK="${BACKUP_DIR}/audit.$(date -u +%Y%m%dT%H%M%SZ)"
  : >"${TMP}/created"
  node mkdir -p "${BACKUP_DIR}"
  node chmod 700 "${BACKUP_DIR}"
  node mkdir -p "${AUDIT_BAK}"
  node chmod 700 "${AUDIT_BAK}"
  local f
  for f in ${AUDIT_FILES}; do
    if node test -f "${AUDIT_DIR}/${f}"; then node cp "${AUDIT_DIR}/${f}" "${AUDIT_BAK}/${f}"; else echo "${f}" >>"${TMP}/created"; fi
  done
  ok "audit files backed up in ${AUDIT_BAK}"
}
audit_restore() {
  [ -n "${AUDIT_BAK}" ] || return 0
  local f failed=""
  # Every file is tried; a failure on one does not skip the rest.
  for f in ${AUDIT_FILES}; do
    if grep -qxF "${f}" "${TMP}/created"; then node rm -f "${AUDIT_DIR}/${f}" || failed="${failed} ${f}"
    else node cp "${AUDIT_BAK}/${f}" "${AUDIT_DIR}/${f}" || failed="${failed} ${f}"; fi
  done
  node chmod 600 "${AUDIT_DIR}/apiserver-audit-client.key" 2>/dev/null || true
  if [ -n "${failed}" ]; then
    warn "could not put back:${failed}. The originals are in ${AUDIT_BAK}; copy them to ${AUDIT_DIR} by hand."
    return 1
  fi
  warn "the audit files on the node are back as they were (backup ${AUDIT_BAK})"
}

same_yaml() {
  cmp -s <(python3 -c 'import sys,yaml;print(yaml.safe_load(open(sys.argv[1])))' "$1") \
         <(python3 -c 'import sys,yaml;print(yaml.safe_load(open(sys.argv[1])))' "$2")
}

show_diff() { diff -u "$1" "$2" | sed -n '3,$p' || true; }

# Exits non-zero unless the kubectl context and the node reached by --node-exec are the same machine.
check_same_cluster() {
  local want got
  want="$(kc get nodes -l node-role.kubernetes.io/control-plane -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}')"
  [ -n "${want}" ] || die "${CONTEXT} reports no control-plane node address"
  got="$(node cat "${MANIFEST}" | sed -n 's/.*--advertise-address=//p' | head -1)"
  [ "${got}" = "${want}" ] || die "--node-exec reaches a node advertising '${got}', but ${CONTEXT}'s control plane is ${want}: wrong node?"
  ok "--node-exec reaches ${CONTEXT}'s control plane (${want})"
}

check_load() {
  [ -n "${MAX_LOAD}" ] || return 0
  local load
  load="$(node cat /proc/loadavg | cut -d' ' -f1)"
  awk -v l="${load}" -v m="${MAX_LOAD}" 'BEGIN{exit !(l<m)}' \
    || die "node load is ${load} (limit ${MAX_LOAD}): an API server restart now could spiral. Try again when it settles."
  ok "node load ${load} is under ${MAX_LOAD}"
}

# --- prepare --------------------------------------------------------------------------------------------------------
cmd_prepare() {
  need DIR dir; need SERVICE_IP service-ip; need NAMESPACES namespaces; need SRC clearance-src; need REF clearance-ref
  require openssl; require go; require git; require tar
  [ ! -e "${DIR}/collector.key" ] || die "${DIR} already holds keys. Use a new --dir to rotate; nothing was changed."
  ( umask 077; mkdir -p "${DIR}" )
  chmod 700 "${DIR}"
  DIR="$(cd "${DIR}" && pwd)"
  log "prepare: ${DIR} (service IP ${SERVICE_IP})"

  ( umask 077; cd "${DIR}"
    cat >openssl.cnf <<EOF
[req]
distinguished_name = dn
[dn]
[ca]
basicConstraints = critical,CA:TRUE,pathlen:0
keyUsage = critical,keyCertSign,cRLSign
[client]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = clientAuth
[server]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = IP:${SERVICE_IP},DNS:${SERVICE}.${NS}.svc
EOF
    mkca() {  # mkca NAME COMMON_NAME
      openssl ecparam -name prime256v1 -genkey -noout -out "$1.key" 2>/dev/null
      openssl req -x509 -new -sha256 -key "$1.key" -days "${CA_DAYS}" -subj "/CN=$2" -config openssl.cnf -extensions ca -out "$1.crt"
    }
    mkleaf() {  # mkleaf NAME COMMON_NAME CA SECTION
      openssl ecparam -name prime256v1 -genkey -noout -out "$1.key" 2>/dev/null
      openssl req -new -sha256 -key "$1.key" -subj "/CN=$2" -config openssl.cnf -out "$1.csr"
      openssl x509 -req -sha256 -in "$1.csr" -CA "$3.crt" -CAkey "$3.key" -CAserial "$3.srl" -CAcreateserial -days "${LEAF_DAYS}" \
        -extfile openssl.cnf -extensions "$4" -out "$1.crt" 2>/dev/null
      rm "$1.csr"
    }
    # Two CAs: one is what the collector trusts for clients, the other what the API server trusts for the collector.
    mkca audit-client-ca observe-audit-client-ca
    mkca collector-server-ca observe-collector-server-ca
    mkleaf apiserver-audit-client kube-apiserver audit-client-ca client
    mkleaf collector "${SERVICE}" collector-server-ca server
    openssl verify -CAfile audit-client-ca.crt apiserver-audit-client.crt >/dev/null
    openssl verify -CAfile collector-server-ca.crt collector.crt >/dev/null
    chmod 600 ./*.key
    printf '%s\n' "${SERVICE_IP}" >service-ip
  )
  ok "certificates written; keys are 0600 in ${DIR}"

  git -C "${SRC}" rev-parse -q --verify "${REF}^{commit}" >/dev/null || die "${SRC} has no ref ${REF} (git fetch --tags?)"
  mkdir "${TMP}/src"
  git -C "${SRC}" archive "${REF}" | tar -x -C "${TMP}/src"
  ( cd "${TMP}/src"
    go run ./providers/observe-k8s/cmd/observe-k8s policy render --namespaces "${NAMESPACES}" >"${DIR}/audit-policy.yaml"
    go run ./providers/observe-k8s/cmd/observe-k8s policy check "${DIR}/audit-policy.yaml" >"${TMP}/check" )
  grep -q "never records a Secret body" "${TMP}/check" || die "policy check did not pass: $(cat "${TMP}/check")"
  ok "audit policy rendered from ${REF} for ${NAMESPACES}: $(cat "${TMP}/check")"

  cat >"${DIR}/webhook.kubeconfig" <<EOF
apiVersion: v1
kind: Config
clusters:
  - name: observe-k8s
    cluster:
      certificate-authority: ${AUDIT_DIR}/collector-server-ca.crt
      server: https://${SERVICE_IP}:${PORT}/audit
users:
  - name: kube-apiserver
    user:
      client-certificate: ${AUDIT_DIR}/apiserver-audit-client.crt
      client-key: ${AUDIT_DIR}/apiserver-audit-client.key
contexts:
  - name: default
    context: {cluster: observe-k8s, user: kube-apiserver}
current-context: default
EOF
  ok "webhook.kubeconfig points at https://${SERVICE_IP}:${PORT}/audit"
}

# --- secret ---------------------------------------------------------------------------------------------------------
cmd_secret() {
  need CONTEXT context; need DIR dir; require kubectl
  for f in collector.crt collector.key audit-client-ca.crt; do [ -s "${DIR}/${f}" ] || die "${DIR}/${f} is missing: run prepare"; done
  kc create namespace "${NS}" --dry-run=client -o yaml | kc apply -f - >/dev/null
  # Server-side apply, so the key is not copied into a last-applied annotation.
  kc -n "${NS}" create secret generic "${TLS_SECRET}" \
    --from-file=tls.crt="${DIR}/collector.crt" --from-file=tls.key="${DIR}/collector.key" \
    --from-file=ca.crt="${DIR}/audit-client-ca.crt" --dry-run=client -o json \
    | kc apply --server-side --field-manager=observe-audit -f - >/dev/null
  ok "${NS}/${TLS_SECRET} is set on ${CONTEXT}"
}

AUDIT_FILES="audit-policy.yaml webhook.kubeconfig collector-server-ca.crt apiserver-audit-client.crt apiserver-audit-client.key"

FILES_CHANGED=""

# gen_manifest HASH OUT: ${TMP}/old.yaml plus the audit flags, mount and volume, stamped with a hash of the audit files in
# ${DIR} (or with HASH when one is given). Writes HASH=<stamp> to ${TMP}/gen.out.
gen_manifest() {
  python3 - "${TMP}/old.yaml" "$2" "${AUDIT_DIR}" "${VOLUME}" "${DIR}" "${ANNOTATION}" "${1:-}" "${AUDIT_FILES}" "${FILES_CHANGED}" >"${TMP}/gen.out" <<'PY'
import sys, yaml, hashlib
src, dst, d, vol, srcdir, ann, forced, files, changed = sys.argv[1:10]
h = hashlib.sha256()
for f in files.split():
    h.update(f.encode() + b"\0" + open(f"{srcdir}/{f}", "rb").read() + b"\0")
digest = h.hexdigest()[:16]
m = yaml.safe_load(open(src))
anns = (m.setdefault("metadata", {}).get("annotations")) or {}
# A stamp forced earlier ("<digest>-<time>") still stands while the files are the same, so a repeat install is a no-op.
current = str(anns.get(ann, ""))
stamp = forced or (current if current.split("-")[0] == digest else digest)
c = m["spec"]["containers"][0]
had_flags = any(a.startswith("--audit-webhook-config-file=") for a in c["command"])
# An install from before the stamp existed, with flags and unchanged files, stays as it is: no restart for a no-op.
if changed or forced or ann in anns or not had_flags:
    anns[ann] = stamp
    m["metadata"]["annotations"] = anns
flags = [
    f"--audit-policy-file={d}/audit-policy.yaml",
    f"--audit-webhook-config-file={d}/webhook.kubeconfig",
    "--audit-webhook-mode=batch",
    "--audit-webhook-version=audit.k8s.io/v1",
    "--audit-webhook-batch-max-wait=5s",
    "--audit-webhook-batch-max-size=100",
    "--audit-webhook-batch-buffer-size=50000",
    "--audit-webhook-initial-backoff=5s",
    "--audit-webhook-truncate-enabled=true",
]
keep = [a for a in c["command"] if not a.startswith(("--audit-policy-file=", "--audit-webhook-"))]
c["command"] = keep + flags
mounts = c.setdefault("volumeMounts", [])
if not any(v.get("name") == vol for v in mounts):
    mounts.append({"name": vol, "mountPath": d, "readOnly": True})
vols = m["spec"].setdefault("volumes", [])
if not any(v.get("name") == vol for v in vols):
    vols.append({"name": vol, "hostPath": {"path": d, "type": "DirectoryOrCreate"}})
open(dst, "w").write(yaml.safe_dump(m, sort_keys=False))
print("HASH=" + stamp)
PY
}

# --- install --------------------------------------------------------------------------------------------------------
cmd_install() {
  need CONTEXT context; need NODE_EXEC node-exec; need DIR dir; require kubectl; require openssl; python_yaml
  local f ip svc_ip ready code
  for f in audit-policy.yaml webhook.kubeconfig collector-server-ca.crt apiserver-audit-client.crt apiserver-audit-client.key service-ip; do
    [ -s "${DIR}/${f}" ] || die "${DIR}/${f} is missing: run prepare"
  done
  ip="$(cat "${DIR}/service-ip")"
  log "install: ${CONTEXT}"

  check_same_cluster
  apiserver_ready || die "${CONTEXT} is not ready before the change; fix that first"
  check_load
  openssl x509 -checkend 2592000 -noout -in "${DIR}/apiserver-audit-client.crt" >/dev/null \
    || die "the API server's client certificate expires within 30 days: prepare a new --dir"

  svc_ip="$(kc -n "${NS}" get svc "${SERVICE}" -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)"
  [ -n "${svc_ip}" ] || die "no Service ${NS}/${SERVICE} on ${CONTEXT}: deploy the collector first (webhook.service.clusterIP=${ip})"
  [ "${svc_ip}" = "${ip}" ] || die "Service ${NS}/${SERVICE} has ClusterIP ${svc_ip}, the certificate was made for ${ip}"
  ready="$(kc -n "${NS}" get deploy "${SERVICE}" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)"
  [ "${ready:-0}" -ge 1 ] || die "the collector on ${CONTEXT} has no ready replica"
  ok "collector is ready at ${svc_ip}"

  node cat "${MANIFEST}" >"${TMP}/old.yaml"

  # Compare before anything is overwritten. A rotation changes these files and leaves the flags alone, and the API server
  # reads them only at startup, so changed files need a restart even when the manifest carries the flags.
  local changed="" nodefile
  for f in ${AUDIT_FILES}; do
    nodefile="${TMP}/node.${f}"
    node cat "${AUDIT_DIR}/${f}" >"${nodefile}" 2>/dev/null || : >"${nodefile}"
    cmp -s "${DIR}/${f}" "${nodefile}" || changed="${changed:+${changed}, }${f}"
    rm -f "${nodefile}"
  done
  FILES_CHANGED="${changed}"
  gen_manifest "" "${TMP}/new.yaml"
  local hash restart_reason=""
  hash="$(sed -n 's/^HASH=//p' "${TMP}/gen.out")"
  if [ -n "${changed}" ] && same_yaml "${TMP}/old.yaml" "${TMP}/new.yaml"; then
    # Files differ on the node but the stamped hash is current (hand-copied files, say): make the manifest change anyway.
    hash="${hash}-$(date -u +%Y%m%dT%H%M%SZ)"
    gen_manifest "${hash}" "${TMP}/new.yaml"
  fi
  if [ -n "${changed}" ]; then restart_reason="audit files changed on the node: ${changed}"; fi
  show_diff <(python3 -c 'import sys,yaml;print(yaml.safe_dump(yaml.safe_load(open(sys.argv[1]))))' "${TMP}/old.yaml") \
            <(python3 -c 'import sys,yaml;print(yaml.safe_dump(yaml.safe_load(open(sys.argv[1]))))' "${TMP}/new.yaml")
  if same_yaml "${TMP}/old.yaml" "${TMP}/new.yaml"; then
    ok "nothing to restart: the audit files and the manifest are already current"
  elif [ -n "${restart_reason}" ] && grep -qF -- "${WANT_FLAG}" "${TMP}/old.yaml"; then
    ok "the API server will restart: ${restart_reason}; the manifest already carries the flags, so its audit-files hash changes"
  else
    ok "the API server will restart: the manifest changes${restart_reason:+ (${restart_reason})}"
  fi
  if [ "${DRY_RUN}" = true ]; then ok "dry run: nothing written"; return 0; fi

  node mkdir -p "${AUDIT_DIR}"
  node chmod 700 "${AUDIT_DIR}"
  if [ -n "${changed}" ]; then audit_backup; fi
  if [ -n "${changed}" ]; then AUDIT_ARMED=1; fi
  trap 'exit 130' INT TERM
  for f in audit-policy.yaml webhook.kubeconfig collector-server-ca.crt apiserver-audit-client.crt; do
    node_write "${DIR}/${f}" "${AUDIT_DIR}/${f}"
  done
  node_write_private "${DIR}/apiserver-audit-client.key" "${AUDIT_DIR}/apiserver-audit-client.key"
  ok "files installed in ${AUDIT_DIR}"

  # The real path with the real identity, before the API server depends on it: 405 means the node reached the
  # collector over the ClusterIP, the server certificate verified, and the client certificate was accepted.
  code="$(node curl -sS --max-time 10 -o /dev/null -w '%{http_code}' \
    --cacert "${AUDIT_DIR}/collector-server-ca.crt" \
    --cert "${AUDIT_DIR}/apiserver-audit-client.crt" --key "${AUDIT_DIR}/apiserver-audit-client.key" \
    "https://${ip}:${PORT}/audit" || true)"
  [ "${code}" = "405" ] || die "the node could not complete mTLS to the collector (HTTP '${code}', want 405); the manifest is unchanged and the audit files are put back. Check NetworkPolicy and the Secret."
  ok "node -> collector mTLS works (HTTP 405 to GET, as expected)"

  # Before the flags, so that creating the mirror is not itself reported as an operation on monitoring.
  kc -n kube-system create configmap audit-policy --from-file=audit-policy.yaml="${DIR}/audit-policy.yaml" --dry-run=client -o yaml \
    | kc apply --server-side --field-manager=observe-audit -f - >/dev/null
  ok "kube-system/audit-policy mirrors the policy"

  if same_yaml "${TMP}/old.yaml" "${TMP}/new.yaml"; then
    AUDIT_ARMED=0
    ok "manifest already carries the flags and the audit files did not change: no restart"
  elif grep -qF -- "${WANT_FLAG}" "${TMP}/old.yaml" && grep -qF -- "${ANNOTATION}" "${TMP}/new.yaml"; then
    apply_manifest "${TMP}/new.yaml" "${hash}"
  else
    apply_manifest "${TMP}/new.yaml"
  fi
  echo "  next: verify"
}

# --- verify ---------------------------------------------------------------------------------------------------------
cmd_verify() {
  need CONTEXT context; require kubectl
  log "verify: ${CONTEXT}"
  apiserver_ready || die "/readyz is not ok"
  ok "/readyz ok"
  grep -qF -- "${WANT_FLAG}" <<<"$(apiserver_command)" || die "the API server is not running with the audit flags"
  ok "audit flags are live"
  kc -n "${NS}" logs "deploy/${SERVICE}" --since=10m >"${TMP}/log" || die "cannot read the collector's log"
  [ -s "${TMP}/log" ] || die "the collector logged nothing in 10 minutes"
  local refused
  refused="$(grep -c "audit batch refused" "${TMP}/log" || true)"
  [ "${refused}" = "0" ] || die "${refused} audit batches refused in the last 10 minutes; read the collector log (401: no certificate, 403: wrong name)"
  ok "no audit batch refused in the last 10 minutes"
  # A client certificate the collector rejects never reaches the handler, so nothing above sees it: the collector's HTTP server logs
  # "TLS handshake error ... remote error: tls: bad certificate" (or "unknown certificate authority") and the API server drops the batch.
  # That is what a rotation looks like when the API server still holds the old client certificate or CA.
  local tlsfail
  tlsfail="$(grep -Ec 'TLS handshake error.*(bad certificate|unknown certificate|certificate required|didn.t provide a certificate|expired certificate|x509:)' "${TMP}/log" || true)"
  [ "${tlsfail}" = "0" ] || die "${tlsfail} TLS handshake failure(s) from clients in the collector log in the last 10 minutes (bad or unknown certificate): the API server probably holds an old client certificate or CA. Re-run install so it restarts, or restart kube-apiserver (see docs/observe-audit.md). If it was just fixed, wait 10 minutes and verify again."
  ok "no TLS handshake failure in the last 10 minutes"
  echo "  this does not prove delivery. Check GET /v1/coverage?scope=<cluster> on the core: source k8s-audit-webhook, now: healthy."
}

# --- check ----------------------------------------------------------------------------------------------------------
# Clearance 0.75.0 still labels protected namespaces `clearance.hangar.io/protected` on every install (docs/product-domain.md,
# "Not migrated in this package"). The permanent-domain key arrives with a later release; accepting both keys is CLR-1's job.
PROTECTED_LABELS="clearance.hangar.io/protected"

cmd_check() {
  need CONTEXT context; require kubectl; python_yaml
  local key policy_file="${TMP}/policy.yaml" source
  : >"${TMP}/protected"
  for key in ${PROTECTED_LABELS}; do
    kc get namespaces -l "${key}=true" -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' >>"${TMP}/protected" 2>"${TMP}/err" \
      || die "cannot list namespaces labelled ${key}=true on ${CONTEXT}: $(cat "${TMP}/err")"
  done
  sort -u -o "${TMP}/protected" "${TMP}/protected"
  log "check: ${CONTEXT}: $(grep -c . "${TMP}/protected" || true) protected namespace(s)"
  if [ -n "${POLICY}" ]; then
    [ -s "${POLICY}" ] || die "${POLICY} is missing or empty"
    cp "${POLICY}" "${policy_file}"; source="${POLICY}"
  else
    source="kube-system/audit-policy on ${CONTEXT}"
    # Only "not found" means no policy; any other error (forbidden, unreachable) stops here with kubectl's own words.
    kc -n kube-system get configmap audit-policy --ignore-not-found -o jsonpath='{.data.audit-policy\.yaml}' >"${policy_file}" 2>"${TMP}/err" \
      || die "cannot read ${source}: $(cat "${TMP}/err")"
    if [ ! -s "${policy_file}" ]; then
      [ -s "${TMP}/protected" ] && die "no installed audit policy (${source}); run install"
      ok "no protected namespaces and no installed audit policy: nothing to cover"; return 0
    fi
  fi
  python3 - "${policy_file}" "${TMP}/protected" "${source}" <<'PY'
import sys, yaml
policy, protected, source = sys.argv[1:4]
pol = yaml.safe_load(open(policy)) or {}
# What the collector reads (clearance internal/providers/observe-k8s): it takes the write verbs create, update, patch, delete and
# deletecollection (collector.go) and only the ResponseComplete stage (collector.go: Stage == "" or "ResponseComplete"), and needs the
# bodies, which only RequestResponse records. RequestReceived is not read (the rendered policy omits it).
writes = ["create", "update", "patch", "delete", "deletecollection"]
need_stage = "ResponseComplete"
want = [l.strip() for l in open(protected) if l.strip()]
policy_omits = set(pol.get("omitStages") or [])
# Per verb, the first rule that matches the verb and the namespace decides, as the API server does. A rule that names resources,
# users, groups or URLs only carves an exception out (the rendered policy's Secret, status and control-plane rules do), so it is
# skipped. The decision covers when it is RequestResponse and neither it nor the policy omits ResponseComplete.
def matches(r, verb, n):
    if r.get("resources") or r.get("nonResourceURLs") or r.get("users") or r.get("userGroups"):
        return False
    verbs = r.get("verbs") or []
    if verbs and verb not in verbs:
        return False
    ns = r.get("namespaces") or []
    return not ns or n in ns
def gaps(n):
    out = []
    for verb in writes:
        rule = next((r for r in pol.get("rules") or [] if matches(r, verb, n)), None)
        if rule is None:
            out.append(f"{verb}: no rule")
        elif rule.get("level") != "RequestResponse":
            out.append(f"{verb}: {rule.get('level')}")
        elif need_stage in policy_omits or need_stage in (rule.get("omitStages") or []):
            out.append(f"{verb}: {need_stage} omitted")
    return out
bad = {n: gaps(n) for n in want}
bad = {n: g for n, g in bad.items() if g}
if bad:
    for n, g in bad.items():
        print(f"  \033[1;31mnot covered\033[0m {n} ({'; '.join(g)})", file=sys.stderr)
    sys.exit(f"error: {len(bad)} protected namespace(s) are not covered by {source}: {', '.join(bad)}")
print(f"  \033[1;32mok\033[0m all {len(want)} protected namespace(s) are covered by {source}")
PY
}

# --- rollback -------------------------------------------------------------------------------------------------------
cmd_rollback() {
  need CONTEXT context; need NODE_EXEC node-exec; require kubectl; python_yaml
  log "rollback: ${CONTEXT}"
  check_same_cluster
  node cat "${MANIFEST}" >"${TMP}/old.yaml"
  python3 - "${TMP}/old.yaml" "${TMP}/new.yaml" "${VOLUME}" <<'PY'
import sys, yaml
src, dst, vol = sys.argv[1:4]
m = yaml.safe_load(open(src))
c = m["spec"]["containers"][0]
c["command"] = [a for a in c["command"] if not a.startswith(("--audit-policy-file=", "--audit-webhook-"))]
c["volumeMounts"] = [v for v in c.get("volumeMounts", []) if v.get("name") != vol]
m["spec"]["volumes"] = [v for v in m["spec"].get("volumes", []) if v.get("name") != vol]
open(dst, "w").write(yaml.safe_dump(m, sort_keys=False))
PY
  if same_yaml "${TMP}/old.yaml" "${TMP}/new.yaml"; then ok "no audit flags in the manifest; nothing to do"; return 0; fi
  node mkdir -p "${BACKUP_DIR}"
  node cp "${MANIFEST}" "${BACKUP_DIR}/kube-apiserver.yaml.$(date -u +%Y%m%dT%H%M%SZ)"
  swap_manifest "${TMP}/new.yaml"
  wait_for_flag absent || die "the API server did not come back without the flags: check the node (crictl ps -a; the kubelet log)"
  ok "audit flags removed; the collector now reports blind, which is the truth"
}

case "${CMD}" in
  prepare) cmd_prepare ;;
  secret) cmd_secret ;;
  install) cmd_install ;;
  verify) cmd_verify ;;
  check) cmd_check ;;
  rollback) cmd_rollback ;;
  *) die "unknown command ${CMD}" ;;
esac
