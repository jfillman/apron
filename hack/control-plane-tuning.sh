#!/usr/bin/env bash
# hack/control-plane-tuning.sh
#
# Control-plane tuning for a single-node kiac/kind cluster whose API server and etcd are slow: stretch the leader-election
# timings of kube-controller-manager and kube-scheduler so one slow lease call stops being fatal. Both components exit
# when they cannot renew their lease within --leader-elect-renew-deadline (default 10 s); the kubelet restarts them; each
# restart re-lists everything from the API server, which is slower still (hangar-dev, 2026-11: 362 and 348 restarts).
# Everything here is static-pod flags on the node, so none of it can be an Argo CD Application (docs/control-plane-tuning.md).
#
# With --cpu-requests it also raises the CPU requests of the four control-plane static pods. The kernel shares CPU between
# cgroups by weight, which follows the CPU request: on a node whose pods request far more than kubeadm's defaults leave the
# control plane (hangar-dev: ~650m of ~9.2 CPU), a CPU spiral gave the API server under 3% of the node, it timed out, and
# the controllers lost their leases. A larger request gives the control plane priority when the node is contended and costs
# nothing when it is idle.
#
#   render   [--cluster-dir DIR] [LEASE FLAGS] [--cpu-requests [CPU FLAGS]]
#              Print the flags and the kubeadm ClusterConfiguration patch that gives a NEW cluster the same values (with
#              --cpu-requests also the kubeadm strategic-merge patches for the CPU requests).
#   plan     --cluster NAME [--node-exec "CMD"] [--cluster-dir DIR] [LEASE FLAGS]       (the default command)
#              READ-ONLY. Print the exact diff of /etc/kubernetes/manifests/kube-{scheduler,controller-manager}.yaml
#              (read with `cat` on the node) and refuse the same cases apply refuses. Writes nothing. With --cpu-requests
#              it also covers etcd.yaml and kube-apiserver.yaml.
#   apply    --cluster NAME ... --yes
#              One component at a time (scheduler, then controller-manager; with --cpu-requests then etcd, then the API
#              server last): back up, edit in place, wait for the static pod to be Ready with the new flags and its lease
#              taken at the new duration (etcd and the API server: Ready with the new request and /readyz ok), hold it for
#              HOLD_MINUTES (default 5) with no restart and no lost lease; on any failure restore that component's backup.
#              Without --yes it prints the plan and stops.
#   verify   --cluster NAME ...      Read-only: flags in the manifests, pods Ready, restart counts, lease durations and holders
#              (with --cpu-requests also the CPU requests, and /readyz).
#   rollback --cluster NAME ... [--component scheduler|controller-manager|etcd|apiserver] [--backup STAMP] --yes
#              Put the newest (or STAMP's) backup back, per component, and wait for the pod. With --cpu-requests the
#              default set is etcd and apiserver (the components whose only change is the CPU request); name the others
#              with --component. Without --cpu-requests it is the scheduler and the controller manager, as before.
#
# CPU FLAGS (all need --cpu-requests; Nm or N): --apiserver-cpu 1000m --etcd-cpu 500m --controller-manager-cpu 200m
# --scheduler-cpu 100m (the defaults). Only resources.requests.cpu of the single container changes; memory requests and
# limits stay, and no CPU limit is added. A request already at the wanted value is left alone; a different one is refused
# unless it is kubeadm's default for that component (apiserver 250m, etcd 100m, controller-manager 200m, scheduler 100m).
# Before each etcd or API server restart apply refuses when the node's 1-minute load average (/proc/loadavg) exceeds its CPU
# count (nproc): restarting them on a node that is already struggling makes a bad moment worse.
#
# LEASE FLAGS: --lease-duration 60s --renew-deadline 40s --retry-period 10s (Ns form; lease > renew > 1.2 x retry, the
# leader-election rule). Defaults are those values; with --cluster-dir they come from the cluster's resolved
# runtime.controlPlane.leaderElection (hack/render.py --print-values).
#
# --cluster NAME is the kubectl context. Identity check (as cluster-identity.sh does for its target): the context must
# exist, have exactly one control-plane node, and that node's own /etc/hostname (read through --node-exec) must equal the
# node's name, so a --node-exec aimed at another cluster's node is refused. --node-exec is the command prefix that runs one
# command in the node, with stdin; default "container exec -i <node>" (kiac). kind: "docker exec -i <node>" or
# "ssh HOST podman exec -i <node>". Only plain argv commands (cat, cp, mv, mkdir, chmod, tee, ls) run in the node.
#
# Safety: the old manifest is kept as /etc/kubernetes/hangar-backup/<component>.yaml.<UTC stamp> (outside manifests/,
# where the kubelet would run it); the new one is written beside it and moved into place (atomic, so the kubelet never
# reads a half-written file) with mode 0600. Touches kube-apiserver.yaml and etcd.yaml only with --cpu-requests. Idempotent: values already
# set the same are left alone; a flag set to a DIFFERENT value is refused (roll back first, or edit it by hand).
# The node's filesystem survives node restarts; a recreated cluster needs `render`'s patch instead.
#
# Environment: HOLD_MINUTES=5, WAIT_SECONDS=300 (pod Ready with the new flags), ACQUIRE_SECONDS=240 (new lease taken),
# POLL_SECONDS=15.

set -euo pipefail

log()  { echo -e "\n\033[1;36m==> $*\033[0m"; }
ok()   { echo -e "  \033[1;32mok\033[0m $*"; }
warn() { echo -e "\033[1;33mwarning: $*\033[0m" >&2; }
die()  { echo -e "\033[1;31merror: $*\033[0m" >&2; exit 1; }
require() { command -v "$1" >/dev/null 2>&1 || die "'$1' is required but not installed."; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANIFEST_DIR="/etc/kubernetes/manifests"
BACKUP_DIR="/etc/kubernetes/hangar-backup"
HOLD_MINUTES="${HOLD_MINUTES:-5}"
WAIT_SECONDS="${WAIT_SECONDS:-300}"
ACQUIRE_SECONDS="${ACQUIRE_SECONDS:-240}"
POLL_SECONDS="${POLL_SECONDS:-15}"
COMPONENTS="scheduler controller-manager"   # apply order: the scheduler is the less critical one

CMD="${1:-plan}"
case "${CMD}" in -h|--help) sed -n '2,60p' "${BASH_SOURCE[0]}"; exit 0 ;; -*) CMD=plan ;; *) [ $# -gt 0 ] && shift ;; esac

CLUSTER=""; NODE_EXEC=""; CLUSTER_DIR=""; LEASE=""; RENEW=""; RETRY=""; YES=false; ONLY=""; STAMP_WANT=""
CPU_ON=false; CPU_APISERVER=""; CPU_ETCD=""; CPU_CM=""; CPU_SCHED=""
while [ $# -gt 0 ]; do
  case "$1" in
    --cluster) CLUSTER="$2"; shift 2 ;;
    --node-exec) NODE_EXEC="$2"; shift 2 ;;
    --cluster-dir) CLUSTER_DIR="$2"; shift 2 ;;
    --lease-duration) LEASE="$2"; shift 2 ;;
    --renew-deadline) RENEW="$2"; shift 2 ;;
    --retry-period) RETRY="$2"; shift 2 ;;
    --cpu-requests) CPU_ON=true; shift ;;
    --apiserver-cpu) CPU_APISERVER="$2"; shift 2 ;;
    --etcd-cpu) CPU_ETCD="$2"; shift 2 ;;
    --controller-manager-cpu) CPU_CM="$2"; shift 2 ;;
    --scheduler-cpu) CPU_SCHED="$2"; shift 2 ;;
    --component) ONLY="$2"; shift 2 ;;
    --backup) STAMP_WANT="$2"; shift 2 ;;
    --yes) YES=true; shift ;;
    -h|--help) sed -n '2,60p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "unknown flag $1" ;;
  esac
done

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

# --- values ---------------------------------------------------------------------------------------------------------
if [ -n "${CLUSTER_DIR}" ]; then
  require jq
  vals="$(python3 "${HERE}/render.py" --cluster "${CLUSTER_DIR%/}/cluster.yaml" --print-values)" \
    || die "render.py --print-values failed for ${CLUSTER_DIR}"
  le() { jq -r ".runtime.controlPlane.leaderElection.$1 // empty" <<<"${vals}"; }
  LEASE="${LEASE:-$(le leaseDuration)}"; RENEW="${RENEW:-$(le renewDeadline)}"; RETRY="${RETRY:-$(le retryPeriod)}"
fi
LEASE="${LEASE:-60s}"; RENEW="${RENEW:-40s}"; RETRY="${RETRY:-10s}"
secs() { [[ "$1" =~ ^[0-9]+s$ ]] || die "'$1' must be whole seconds like 60s"; echo "${1%s}"; }
LEASE_S="$(secs "${LEASE}")"; RENEW_S="$(secs "${RENEW}")"; RETRY_S="$(secs "${RETRY}")"
# client-go's rule: leaseDuration > renewDeadline > JitterFactor (1.2) x retryPeriod.
[ "${LEASE_S}" -gt "${RENEW_S}" ] || die "lease duration (${LEASE}) must be greater than the renew deadline (${RENEW})"
[ $((RENEW_S * 10)) -gt $((RETRY_S * 12)) ] || die "renew deadline (${RENEW}) must be greater than 1.2 x the retry period (${RETRY})"
FLAGS="--leader-elect-lease-duration=${LEASE} --leader-elect-renew-deadline=${RENEW} --leader-elect-retry-period=${RETRY}"

# CPU requests (--cpu-requests): Nm or N, nonzero.
CPU_GIVEN="${CPU_APISERVER}${CPU_ETCD}${CPU_CM}${CPU_SCHED}"
CPU_APISERVER="${CPU_APISERVER:-1000m}"; CPU_ETCD="${CPU_ETCD:-500m}"; CPU_CM="${CPU_CM:-200m}"; CPU_SCHED="${CPU_SCHED:-100m}"
if [ "${CPU_ON}" = true ]; then
  for _v in "${CPU_APISERVER}" "${CPU_ETCD}" "${CPU_CM}" "${CPU_SCHED}"; do
    [[ "${_v}" =~ ^[0-9]+m?$ ]] && [ "${_v%m}" -gt 0 ] || die "CPU request '${_v}' must be N or Nm (for example 1000m or 1), and not zero"
  done
  COMPONENTS="scheduler controller-manager etcd apiserver"   # the API server last
fi
# The CPU flags need the switch: silently ignoring a value the operator typed would hide a mistake.
if [ "${CPU_ON}" = false ] && [ -n "${CPU_GIVEN}" ]; then
  die "--apiserver-cpu, --etcd-cpu, --controller-manager-cpu and --scheduler-cpu need --cpu-requests"
fi

pod_base() { case "$1" in etcd) echo etcd ;; apiserver) echo kube-apiserver ;; *) echo "kube-$1" ;; esac; }   # scheduler -> kube-scheduler
has_lease() { case "$1" in scheduler|controller-manager) return 0 ;; *) return 1 ;; esac; }
cpu_want() { case "$1" in apiserver) echo "${CPU_APISERVER}" ;; etcd) echo "${CPU_ETCD}" ;; controller-manager) echo "${CPU_CM}" ;; scheduler) echo "${CPU_SCHED}" ;; esac; }
cpu_kubeadm_default() { case "$1" in apiserver) echo 250m ;; etcd) echo 100m ;; controller-manager) echo 200m ;; scheduler) echo 100m ;; esac; }
valid_component() {
  if [ "${CPU_ON}" = true ]; then case "$1" in scheduler|controller-manager|etcd|apiserver) ;; *) die "--component must be scheduler, controller-manager, etcd or apiserver" ;; esac
  else case "$1" in scheduler|controller-manager) ;; *) die "--component must be scheduler or controller-manager (etcd and apiserver need --cpu-requests)" ;; esac; fi
}
[ -z "${ONLY}" ] || valid_component "${ONLY}"
components() { if [ -n "${ONLY}" ]; then echo "${ONLY}"; else echo "${COMPONENTS}"; fi; }
# rollback: with --cpu-requests the default set is etcd and apiserver, so it does not also undo the lease flags.
rollback_components() { if [ -n "${ONLY}" ]; then echo "${ONLY}"; elif [ "${CPU_ON}" = true ]; then echo "etcd apiserver"; else echo "${COMPONENTS}"; fi; }
# What a component's change is, for messages.
what() { if has_lease "$1" && [ "${CPU_ON}" = true ]; then echo "${FLAGS} and cpu request $(cpu_want "$1")"; elif has_lease "$1"; then echo "${FLAGS}"; else echo "cpu request $(cpu_want "$1")"; fi; }

# --- render ---------------------------------------------------------------------------------------------------------
cmd_render() {
  echo "# kube-controller-manager and kube-scheduler flags: ${FLAGS}"
  echo "# kubeadm ClusterConfiguration patch (templates/hack/kind-config.yaml renders the same):"
  cat <<PATCH
kind: ClusterConfiguration
controllerManager:
  extraArgs:
    - name: leader-elect-lease-duration
      value: "${LEASE}"
    - name: leader-elect-renew-deadline
      value: "${RENEW}"
    - name: leader-elect-retry-period
      value: "${RETRY}"
scheduler:
  extraArgs:
    - name: leader-elect-lease-duration
      value: "${LEASE}"
    - name: leader-elect-renew-deadline
      value: "${RENEW}"
    - name: leader-elect-retry-period
      value: "${RETRY}"
PATCH
  [ "${CPU_ON}" = true ] || return 0
  local comp
  echo "# CPU requests: one kubeadm strategic-merge patch file per component, in the node's /kind/kubeadm-patches"
  echo "# (templates/hack/kubeadm-patches/ renders the defaults; kubeadm names the file after the static pod):"
  for comp in apiserver etcd controller-manager scheduler; do
    echo "# --- $(pod_base "${comp}")+strategic.yaml"
    cat <<PATCH
spec:
  containers:
    - name: $(pod_base "${comp}")
      resources:
        requests:
          cpu: $(cpu_want "${comp}")
PATCH
  done
}

# --- node helpers ---------------------------------------------------------------------------------------------------
# stdin is /dev/null except for node_write (ssh and container exec -i leave a terminal stdin non-blocking).
node_exec() { local -a pre; read -r -a pre <<<"${NODE_EXEC}"; "${pre[@]}" "$@"; }
node() { node_exec "$@" </dev/null; }
node_read() { node cat "$1"; }
node_write() { node_exec tee "$2" <"$1" >/dev/null; }   # node_write LOCALFILE NODEPATH
kc() { kubectl --context "${CLUSTER}" --request-timeout=20s "$@"; }

NODE=""
confirm_identity() {
  [ -n "${CLUSTER}" ] || die "--cluster NAME (the kubectl context) is required for ${CMD}"
  require kubectl; require jq; require python3
  python3 -c 'import yaml' 2>/dev/null || die "python3 with PyYAML is required (pip install pyyaml)."
  kubectl config get-contexts -o name 2>/dev/null | grep -qx -- "${CLUSTER}" || die "no kubectl context named ${CLUSTER}"
  local nodes
  nodes="$(kc get nodes -l node-role.kubernetes.io/control-plane -o name 2>/dev/null)" || die "cannot list ${CLUSTER}'s control-plane nodes"
  [ "$(grep -c . <<<"${nodes}")" -eq 1 ] || die "${CLUSTER} has $(grep -c . <<<"${nodes}") control-plane nodes; this script handles exactly one"
  NODE="${nodes#node/}"
  [ -n "${NODE_EXEC}" ] || NODE_EXEC="container exec -i ${NODE}"
  local host
  host="$(node_read /etc/hostname | tr -d '[:space:]')" || die "cannot read /etc/hostname through --node-exec '${NODE_EXEC}'"
  [ "${host}" = "${NODE}" ] || die "identity mismatch: ${CLUSTER}'s control-plane node is ${NODE}, but --node-exec '${NODE_EXEC}' reaches ${host}"
  ok "${CLUSTER}: control-plane node ${NODE}, reached through '${NODE_EXEC}'"
}

# --- the edit -------------------------------------------------------------------------------------------------------
# edit_manifest COMP OLD NEW: add the three lease flags to the command list of the controller manager and the scheduler, and
# (with --cpu-requests) set resources.requests.cpu, in place: lines inserted or one value replaced; nothing else in the file
# is touched or re-formatted. Exit 0 = changed, 10 = already set, other = refused.
edit_manifest() {
  local comp="$1" lease=""
  has_lease "${comp}" && lease=yes
  python3 - "$2" "$3" "${lease}" "${LEASE}" "${RENEW}" "${RETRY}" "$([ "${CPU_ON}" = true ] && cpu_want "${comp}")" "$(cpu_kubeadm_default "${comp}")" <<'PY'
import re, sys, yaml
src, dst, with_lease, lease, renew, retry, cpu, cpu_default = sys.argv[1:9]
want = {"leader-elect-lease-duration": lease, "leader-elect-renew-deadline": renew, "leader-elect-retry-period": retry}
text = open(src).read()
doc = yaml.safe_load(text)
containers = doc["spec"]["containers"]
if len(containers) != 1:
    print("refused: expected exactly one container, found %d" % len(containers), file=sys.stderr); sys.exit(2)
c = containers[0]
cmd = c["command"]
def fail(msg): print("refused: " + msg, file=sys.stderr); sys.exit(2)
missing = []
if with_lease:
    if "--leader-elect=false" in cmd:
        fail("leader election is disabled in this manifest (--leader-elect=false): the lease flags would do nothing")
    for name, value in want.items():
        have = [a for a in cmd if a == f"--{name}" or a.startswith(f"--{name}=")]
        if not have:
            missing.append(f"--{name}={value}")
        elif have != [f"--{name}={value}"]:
            fail(f"--{name} is already set to {have[0]!r}, not {value}: refusing to override it (roll back first, or edit by hand)")
cpu_change = None   # None = nothing; "replace" or "insert"
if cpu:
    req = (c.get("resources") or {}).get("requests")
    if req is None:
        fail("the container has no resources.requests block; refusing to guess where the CPU request goes")
    have = req.get("cpu")
    if have is None:
        cpu_change = "insert"
    elif str(have) == cpu:
        pass
    elif str(have) == cpu_default:
        cpu_change = "replace"
    else:
        fail(f"resources.requests.cpu is already {have!s}, not {cpu} (kubeadm's default is {cpu_default}): refusing to override it (roll back first, or edit by hand)")
if not missing and cpu_change is None:
    sys.exit(10)
lines = text.splitlines(keepends=True)
want_doc = yaml.safe_load(text)
if missing:
    start = next((i for i, l in enumerate(lines) if re.match(r"^\s*- command:\s*$", l)), None)
    if start is None:
        fail("the container's `- command:` block was not found in the expected block style")
    first = start + 1
    indent = re.match(r"^(\s*)- ", lines[first]).group(1)
    last = first
    while last + 1 < len(lines) and re.match(rf"^{indent}- ", lines[last + 1]):
        last += 1
    if last - first + 1 != len(cmd):
        fail(f"found {last - first + 1} command lines but the manifest has {len(cmd)} arguments")
    lines = lines[: last + 1] + [f"{indent}- {m}\n" for m in missing] + lines[last + 1:]
    want_doc["spec"]["containers"][0]["command"] = cmd + missing
if cpu_change:
    # the one `requests:` line of the container (resources.requests); its children are indented deeper
    rq = [i for i, l in enumerate(lines) if re.match(r"^\s+requests:\s*$", l)]
    if len(rq) != 1:
        fail(f"found {len(rq)} `requests:` blocks in the expected block style, wanted exactly one")
    i = rq[0]
    ind = re.match(r"^(\s*)", lines[i]).group(1)
    j = i + 1
    child = None
    while j < len(lines) and re.match(rf"^{ind}\s+\S", lines[j]):
        child = re.match(r"^(\s*)", lines[j]).group(1) if child is None else child
        if re.match(r"^\s+cpu:\s", lines[j]):
            break
        j += 1
    if cpu_change == "replace":
        if j >= len(lines) or not re.match(r"^\s+cpu:\s", lines[j]):
            fail("the cpu request line was not found in the expected block style")
        lines[j] = re.sub(r"cpu:\s.*$", f"cpu: {cpu}", lines[j].rstrip("\n")) + "\n"
    else:
        lines.insert(i + 1, f"{child or ind + '  '}cpu: {cpu}\n")
    want_doc["spec"]["containers"][0]["resources"]["requests"]["cpu"] = cpu
open(dst, "w").write("".join(lines))
# The edit must be exactly the added arguments and the one CPU request, nothing else (no limit, no memory change).
new = yaml.safe_load("".join(lines))
if cpu:
    new["spec"]["containers"][0]["resources"]["requests"]["cpu"] = str(new["spec"]["containers"][0]["resources"]["requests"].get("cpu"))
    want_doc["spec"]["containers"][0]["resources"]["requests"]["cpu"] = str(want_doc["spec"]["containers"][0]["resources"]["requests"].get("cpu"))
if new != want_doc:
    fail("internal check: the edited manifest differs from the original by more than the intended change")
PY
}

# prepare COMP: read the manifest, write TMP/COMP.old and TMP/COMP.new; sets STATE_<comp> to changed|same.
prepare() {
  local comp="$1" file rc=0
  file="${MANIFEST_DIR}/$(pod_base "${comp}").yaml"
  node_read "${file}" >"${TMP}/${comp}.old" || die "cannot read ${file} on ${NODE}"
  [ -s "${TMP}/${comp}.old" ] || die "${file} on ${NODE} is empty"
  edit_manifest "${comp}" "${TMP}/${comp}.old" "${TMP}/${comp}.new" || rc=$?
  case "${rc}" in
    0) echo changed >"${TMP}/${comp}.state" ;;
    10) cp "${TMP}/${comp}.old" "${TMP}/${comp}.new"; echo same >"${TMP}/${comp}.state" ;;
    *) return 1 ;;
  esac
}
state() { cat "${TMP}/$1.state"; }

show_plan() {
  local comp file
  for comp in $(components); do
    file="${MANIFEST_DIR}/$(pod_base "${comp}").yaml"
    echo
    if [ "$(state "${comp}")" = same ]; then
      ok "${comp}: $(what "${comp}") already set in ${file}; nothing to change"
    else
      echo "--- ${comp}: ${NODE}:${file}"
      diff -u -L "${file} (current)" -L "${file} (planned)" "${TMP}/${comp}.old" "${TMP}/${comp}.new" || true
    fi
  done
}

cpu_summary() { if [ "${CPU_ON}" = true ]; then echo "; cpu requests apiserver ${CPU_APISERVER} / etcd ${CPU_ETCD} / controller-manager ${CPU_CM} / scheduler ${CPU_SCHED}"; fi; }

cmd_plan() {
  log "plan: ${CLUSTER} leader election lease ${LEASE} / renew ${RENEW} / retry ${RETRY}$(cpu_summary) (read-only)"
  confirm_identity
  local comp; for comp in $(components); do prepare "${comp}" || die "${comp}: refused (see above); nothing was changed"; done
  show_plan
  echo; ok "plan only: nothing written. To apply: $0 apply --cluster ${CLUSTER}$([ "${CPU_ON}" = true ] && echo " --cpu-requests") --yes"
}

# --- waiting --------------------------------------------------------------------------------------------------------
pod_json() { kc -n kube-system get pod "$(pod_base "$1")-${NODE}" -o json 2>/dev/null; }
lease_json() { kc -n kube-system get lease "$(pod_base "$1")" -o json 2>/dev/null; }

# Ready, has the flags and the CPU request, and its container started after $2 (a UTC timestamp).
pod_up_with_flags() {
  local comp="$1" since="$2" f="--leader-elect-lease-duration=${LEASE}" c=""
  has_lease "${comp}" || f=""
  [ "${CPU_ON}" = false ] || c="$(cpu_want "${comp}")"
  # The API server returns CPU quantities in canonical form (1000m comes back as 1), so compare millicores, not text.
  pod_json "${comp}" | jq -e --arg f "${f}" --arg c "${c}" --arg s "${since}" '
    def milli: tostring | if endswith("m") then rtrimstr("m") | tonumber else tonumber * 1000 end;
    ($f == "" or (.spec.containers[0].command | index($f)) != null)
    and ($c == "" or ((.spec.containers[0].resources.requests.cpu // 0) | milli) == ($c | milli))
    and ((.status.conditions // []) | any(.type == "Ready" and .status == "True"))
    and ((.status.containerStatuses[0].state.running.startedAt // "") >= $s)' >/dev/null 2>&1
}
# The API server answers /readyz with ok (etcd and the API server have no lease to look at). Unreachable counts as not ok.
readyz_ok() { [ "$(kc get --raw /readyz 2>/dev/null)" = ok ]; }
restarts() { pod_json "$1" | jq -r '.status.containerStatuses[0].restartCount // empty' 2>/dev/null; }

# Lease facts as "duration holder transitions age_seconds".
lease_facts() {
  lease_json "$1" | jq -r '[.spec.leaseDurationSeconds, (.spec.holderIdentity // "-"), (.spec.leaseTransitions // 0),
    (now - ((.spec.renewTime // "1970-01-01T00:00:00Z") | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) | floor)] | @tsv' 2>/dev/null
}

# etcd and the API server: /readyz must answer ok (the API server may be unreachable for up to WAIT_SECONDS while it
# restarts), then hold for HOLD_MINUTES with no restart and /readyz still ok.
hold_readyz() {
  local comp="$1" base_restarts="$2" deadline fails=0 t_end now_restarts
  deadline=$((SECONDS + WAIT_SECONDS))
  while ! readyz_ok; do
    [ ${SECONDS} -lt ${deadline} ] || { warn "${comp}: /readyz is not ok after ${WAIT_SECONDS}s"; return 1; }
    sleep "${POLL_SECONDS}"
  done
  ok "${comp}: /readyz ok"
  echo "  holding for ${HOLD_MINUTES} min: no restart, /readyz ok"
  t_end=$((SECONDS + HOLD_MINUTES * 60))
  while [ ${SECONDS} -lt ${t_end} ]; do
    sleep "${POLL_SECONDS}"
    now_restarts="$(restarts "${comp}")" || now_restarts=""   # read once: a failed read is "unreadable", never "restarted"
    if ! readyz_ok || [ -z "${now_restarts}" ]; then
      fails=$((fails + 1))
      [ ${fails} -lt 3 ] || { warn "${comp}: API unreadable or /readyz not ok 3 times in a row during the hold"; return 1; }
      continue
    fi
    fails=0
    [ "${now_restarts}" = "${base_restarts}" ] || { warn "${comp}: restarted during the hold (restartCount ${base_restarts} -> ${now_restarts})"; return 1; }
  done
  ok "${comp}: held for ${HOLD_MINUTES} min, restartCount ${base_restarts}"
}

# After a restart: wait for the new instance to take the lease at the new duration, then hold it.
wait_and_hold() {
  local comp="$1" since="$2" deadline facts dur holder trans age base_restarts base_trans base_holder fails=0 t_end now_restarts
  deadline=$((SECONDS + WAIT_SECONDS))
  while ! pod_up_with_flags "${comp}" "${since}"; do
    [ ${SECONDS} -lt ${deadline} ] || { warn "${comp}: pod not Ready with the new settings after ${WAIT_SECONDS}s"; return 1; }
    sleep "${POLL_SECONDS}"
  done
  ok "${comp}: pod Ready with the new $(has_lease "${comp}" && echo flags || echo "cpu request")"
  until base_restarts="$(restarts "${comp}")" && [ -n "${base_restarts}" ]; do
    [ ${SECONDS} -lt ${deadline} ] || { warn "${comp}: restart count unreadable after ${WAIT_SECONDS}s"; return 1; }
    sleep "${POLL_SECONDS}"
  done
  if ! has_lease "${comp}"; then hold_readyz "${comp}" "${base_restarts}"; return; fi
  deadline=$((SECONDS + ACQUIRE_SECONDS))
  while :; do
    facts="$(lease_facts "${comp}")" || facts=""
    if [ -n "${facts}" ]; then
      read -r dur holder trans age <<<"${facts}"
      if [ "${dur}" = "${LEASE_S}" ] && [[ "${holder}" == "${NODE}_"* ]] && [ "${age}" -lt "${LEASE_S}" ]; then break; fi
    fi
    [ ${SECONDS} -lt ${deadline} ] || { warn "${comp}: lease not taken at ${LEASE_S}s within ${ACQUIRE_SECONDS}s (last: ${facts:-unreadable})"; return 1; }
    sleep "${POLL_SECONDS}"
  done
  base_trans="${trans}"; base_holder="${holder}"
  ok "${comp}: lease held by ${holder} at ${dur}s (transitions ${trans})"
  echo "  holding for ${HOLD_MINUTES} min: no restart, no lost lease"
  t_end=$((SECONDS + HOLD_MINUTES * 60))
  while [ ${SECONDS} -lt ${t_end} ]; do
    sleep "${POLL_SECONDS}"
    facts="$(lease_facts "${comp}")" || facts=""
    now_restarts="$(restarts "${comp}")" || now_restarts=""
    if [ -z "${facts}" ] || [ -z "${now_restarts}" ]; then
      fails=$((fails + 1))
      [ ${fails} -lt 3 ] || { warn "${comp}: API unreadable 3 times in a row during the hold"; return 1; }
      continue
    fi
    fails=0
    read -r dur holder trans age <<<"${facts}"
    [ "${now_restarts}" = "${base_restarts}" ] || { warn "${comp}: restarted during the hold (restartCount ${base_restarts} -> ${now_restarts})"; return 1; }
    [ "${holder}" = "${base_holder}" ] && [ "${trans}" = "${base_trans}" ] || { warn "${comp}: lease lost during the hold (holder ${holder}, transitions ${trans})"; return 1; }
    [ "${age}" -lt "${LEASE_S}" ] || { warn "${comp}: lease not renewed for ${age}s (lease is ${LEASE_S}s)"; return 1; }
  done
  ok "${comp}: held the lease for ${HOLD_MINUTES} min, restartCount ${base_restarts}"
}

# --- apply / rollback -----------------------------------------------------------------------------------------------
# Install LOCALFILE as the component's manifest: write beside the backups, then mv (atomic) into manifests/, mode 0600.
install_manifest() {
  local comp="$1" local_file="$2" file tmpn
  file="${MANIFEST_DIR}/$(pod_base "${comp}").yaml"
  tmpn="${BACKUP_DIR}/.$(pod_base "${comp}").yaml.incoming"
  node_write "${local_file}" "${tmpn}"
  node chmod 600 "${tmpn}"
  node_read "${tmpn}" | cmp -s - "${local_file}" || { node rm -f "${tmpn}" 2>/dev/null || true; die "the copy staged on the node differs from the local file; nothing installed"; }
  node mv "${tmpn}" "${file}"
}

restore() {   # restore COMP BACKUPPATH
  local comp="$1" backup="$2"
  node_read "${backup}" >"${TMP}/${comp}.restore"
  [ -s "${TMP}/${comp}.restore" ] || die "backup ${backup} is empty or unreadable; restore it by hand: cp ${backup} ${MANIFEST_DIR}/$(pod_base "${comp}").yaml"
  install_manifest "${comp}" "${TMP}/${comp}.restore"
}

wait_old_pod() {   # best effort after a restore: pod Ready again
  local comp="$1" deadline=$((SECONDS + WAIT_SECONDS))
  sleep "${POLL_SECONDS}"
  while [ ${SECONDS} -lt ${deadline} ]; do
    pod_json "${comp}" | jq -e '(.status.conditions // []) | any(.type == "Ready" and .status == "True")' >/dev/null 2>&1 && return 0
    sleep "${POLL_SECONDS}"
  done
  return 1
}

# Refuse to restart etcd or the API server while the node's 1-minute load average exceeds its CPU count.
load_guard() {
  local load ncpu
  load="$(node_read /proc/loadavg | awk '{print $1}')" || load=""
  ncpu="$(node nproc | tr -d '[:space:]')" || ncpu=""
  [[ "${load}" =~ ^[0-9]+(\.[0-9]+)?$ ]] && [[ "${ncpu}" =~ ^[0-9]+$ ]] || die "cannot read the node's load average (/proc/loadavg) and CPU count (nproc) through --node-exec; refusing to restart etcd or the API server blind"
  if awk -v l="${load}" -v n="${ncpu}" 'BEGIN { exit !(l > n) }'; then
    die "the node's 1-minute load average (${load}) exceeds its CPU count (${ncpu}): not restarting etcd or the API server while it is this busy. Wait for the load to fall (or stop what is causing it) and run apply again; nothing was changed for $1"
  fi
  ok "$1: load average ${load} within ${ncpu} CPUs"
}

apply_one() {
  local comp="$1" stamp since backup file
  file="${MANIFEST_DIR}/$(pod_base "${comp}").yaml"
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"; backup="${BACKUP_DIR}/$(pod_base "${comp}").yaml.${stamp}"
  log "${comp}: ${file}"
  has_lease "${comp}" || load_guard "${comp}"
  node mkdir -p "${BACKUP_DIR}"
  node cp -p "${file}" "${backup}"
  node_read "${backup}" | cmp -s - "${TMP}/${comp}.old" || die "backup ${backup} does not match the manifest just read; nothing changed"
  ok "backup: ${backup}"
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  install_manifest "${comp}" "${TMP}/${comp}.new"
  if has_lease "${comp}"; then echo "  manifest installed; the kubelet restarts the static pod (up to ${WAIT_SECONDS}s wait, then ${ACQUIRE_SECONDS}s for the lease)"
  else echo "  manifest installed; the kubelet restarts the static pod (up to ${WAIT_SECONDS}s wait, then /readyz; the API server is briefly unreachable)"; fi
  if wait_and_hold "${comp}" "${since}"; then return 0; fi
  warn "${comp}: restoring ${backup}"
  restore "${comp}" "${backup}"
  wait_old_pod "${comp}" && echo "  restored; ${comp} is Ready on the old manifest" \
    || warn "${comp} is not Ready yet on the old manifest either: check the node (crictl ps -a; the kubelet log)"
  die "${comp}: change rolled back"
}

cmd_apply() {
  log "apply: ${CLUSTER} leader election lease ${LEASE} / renew ${RENEW} / retry ${RETRY}$(cpu_summary)"
  confirm_identity
  local comp pending=false
  for comp in $(components); do
    prepare "${comp}" || die "${comp}: refused (see above); nothing was changed on any component"
    if [ "$(state "${comp}")" = changed ]; then pending=true; fi
  done
  show_plan
  if [ "${pending}" = false ]; then echo; ok "already set everywhere; nothing to do"; return 0; fi
  [ "${YES}" = true ] || { echo; ok "plan only: re-run with --yes to apply"; return 0; }
  for comp in $(components); do   # fail before touching anything if the node is too busy for the etcd / API server restart
    if [ "$(state "${comp}")" = changed ] && ! has_lease "${comp}"; then load_guard "${comp}"; fi
  done
  for comp in $(components); do
    [ "$(state "${comp}")" = changed ] || continue
    apply_one "${comp}"
  done
  echo; ok "applied. Re-check any time: $0 verify --cluster ${CLUSTER}"
}

cmd_rollback() {
  log "rollback: ${CLUSTER}"
  confirm_identity
  local comp backup list now
  now="$(date -u +%Y%m%dT%H%M%SZ)"
  for comp in $(rollback_components); do
    list="$(node ls -1 "${BACKUP_DIR}" | grep -E "^$(pod_base "${comp}")\.yaml\.[0-9]{8}T[0-9]{6}Z\$" | sort || true)"
    [ -n "${list}" ] || die "no backups of $(pod_base "${comp}").yaml in ${BACKUP_DIR}"
    if [ -n "${STAMP_WANT}" ]; then
      backup="$(grep -F -- ".${STAMP_WANT}" <<<"${list}" | tail -n1 || true)"
      [ -n "${backup}" ] || die "no backup ${STAMP_WANT} of ${comp}; have: $(tr '\n' ' ' <<<"${list}")"
    else
      backup="$(tail -n1 <<<"${list}")"
    fi
    backup="${BACKUP_DIR}/${backup}"
    node_read "${backup}" >"${TMP}/${comp}.restore"
    echo "--- ${comp}: ${backup} -> ${MANIFEST_DIR}/$(pod_base "${comp}").yaml"
    node_read "${MANIFEST_DIR}/$(pod_base "${comp}").yaml" >"${TMP}/${comp}.cur"
    diff -u -L "current" -L "${backup##*/}" "${TMP}/${comp}.cur" "${TMP}/${comp}.restore" || true
    [ "${YES}" = true ] || continue
    node cp -p "${MANIFEST_DIR}/$(pod_base "${comp}").yaml" "${BACKUP_DIR}/$(pod_base "${comp}").yaml.pre-rollback-${now}"
    restore "${comp}" "${backup}"
    wait_old_pod "${comp}" && ok "${comp}: restored and Ready" || warn "${comp} is not Ready yet: check the node (crictl ps -a; the kubelet log)"
  done
  [ "${YES}" = true ] || { echo; ok "plan only: re-run with --yes to restore"; }
}

# --- verify ---------------------------------------------------------------------------------------------------------
cmd_verify() {
  log "verify: ${CLUSTER}"
  confirm_identity
  local comp bad=0 facts dur holder trans age rs
  for comp in $(components); do
    prepare "${comp}" || { warn "${comp}: manifest has the flags set to other values or cannot be edited"; bad=1; continue; }
    if [ "$(state "${comp}")" = same ]; then ok "${comp}: manifest has $(what "${comp}")"; else warn "${comp}: manifest does not have $(what "${comp}")"; bad=1; continue; fi
    if pod_json "${comp}" | jq -e '(.status.conditions // []) | any(.type == "Ready" and .status == "True")' >/dev/null 2>&1; then
      rs="$(restarts "${comp}")"; ok "${comp}: pod Ready, restartCount ${rs}"
    else warn "${comp}: pod not Ready"; bad=1; continue; fi
    if ! has_lease "${comp}"; then
      if pod_up_with_flags "${comp}" "1970-01-01T00:00:00Z"; then ok "${comp}: running pod has cpu request $(cpu_want "${comp}")"
      else warn "${comp}: running pod does not show cpu request $(cpu_want "${comp}")"; bad=1; fi
      if readyz_ok; then ok "${comp}: /readyz ok"; else warn "${comp}: /readyz is not ok"; bad=1; fi
      continue
    fi
    facts="$(lease_facts "${comp}")" || facts=""
    [ -n "${facts}" ] || { warn "${comp}: lease unreadable"; bad=1; continue; }
    read -r dur holder trans age <<<"${facts}"
    if [ "${dur}" = "${LEASE_S}" ] && [[ "${holder}" == "${NODE}_"* ]] && [ "${age}" -lt "${LEASE_S}" ]; then
      ok "${comp}: lease ${dur}s held by ${holder}, renewed ${age}s ago, transitions ${trans}"
    else warn "${comp}: lease is ${dur}s held by ${holder}, renewed ${age}s ago (want ${LEASE_S}s on ${NODE}, fresh)"; bad=1; fi
  done
  echo "  restartCount only ever grows: compare it to an earlier reading over hours to see the crash-loop has stopped."
  [ "${bad}" -eq 0 ] || die "verify found problems"
}

case "${CMD}" in
  render) cmd_render ;;
  plan) cmd_plan ;;
  apply) cmd_apply ;;
  rollback) cmd_rollback ;;
  verify) cmd_verify ;;
  *) die "usage: $0 render|plan|apply|verify|rollback [flags] (see the header)" ;;
esac
