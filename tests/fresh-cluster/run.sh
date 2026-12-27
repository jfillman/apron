#!/usr/bin/env bash
# tests/fresh-cluster/run.sh - the fresh-cluster sync test (AW-5). GitHub Actions only (.github/workflows/fresh-cluster.yaml):
# it creates a kind cluster and installs the whole dev profile, which is far too heavy for a laptop.
#
# What it proves: an empty cluster, given the dev profile's render and the steps docs/after-up.md gives a person, ends with
# every Argo CD Application Synced and Healthy. It is the test bug 2 of the AWS install needed (glidepath-control-plane
# never synced: its PreSync hooks were in fulcio-system, which nothing created): namespace-order and CRD-order mistakes
# only show on a cluster that has never seen the render. Then, through the Gateway's clearance.<domain> route, a test
# client registers a clearance, reads it back and reads its grant the way a remote gate's CMP and PreSync wait Job do
# (POST /v1/clearances, GET /v1/clearances/{id}, GET /v1/clearances/{id}/wait), the routes apron#311 added.
#
#   tests/fresh-cluster/run.sh                       the whole test (the observability stack left out, see below)
#   FRESH_OBSERVABILITY=true tests/fresh-cluster/run.sh
#                                                    keep the observability stack, as the dev profile has it
#   FRESH_DROP=50-glidepath/sigstore-namespace tests/fresh-cluster/run.sh
#                                                    the negative: remove that rendered directory before the cluster
#                                                    sees it; the test must fail, naming the app it breaks
#
# Steps, as a person would take them (docs/cli.md, docs/after-up.md):
#   1. render: apron's new_cluster.py and render.py, the dev profile on the kind runtime, as cluster FRESH_NAME
#      (default fresh-dev). The cluster repo and its tenants repo are served from this runner over git's smart HTTP on
#      TLS (git_http.py) at the kind network's gateway address, so Argo CD in the cluster reads them as it reads GitHub.
#      clearance.feedReaders names a remote gate agent, so the gate host routes the remote gate's calls (step 7).
#   1b. both Argo CD instances' Redis images, read from the render (redis_images.py) and pulled on the runner with retries.
#   2. apron up: creates the kind cluster, installs Calico and Argo CD, and stops at the hand-planted Secrets. The Redis images
#      are then loaded into the kind nodes.
#   3. the hand-planted Secrets, with throwaway values made here (openssl rand) that never leave the runner, and a
#      Repository Secret per served repo (insecure: the certificate is self-signed, made in step 1).
#   4. apron up again: applies the root app-of-apps. apron fleet add writes the cluster's own record (cluster-registry).
#   5. the manual syncs, in docs/after-up.md's order (apps.py manual), one `argocd app sync --core` each.
#   6. apps.py wait: every app Synced and Healthy within FRESH_TIMEOUT seconds, else the first failing app and its last
#      sync message. The test has no secret provider, so while platform-secret-store is not Ready the health (only) of the apps
#      in apps.py's SECRET_STORE_DEPENDENT is excused, each printed. Step 6b still requires glidepath-catalog and the broker.
#   7. gate-routes.sh: the remote gate's calls on clearance.<domain>.
#   8. the AgentRun reaper: a run started before its CRD existed (step 5a, between the root and the manual syncs)
#      succeeded, and no reaper Job failed.
#
# Left out (I-8, M-57): the observability stack. The dev profile on a 4-CPU runner took the kind node NotReady (runs 48961861286,
# 48961869457, 48961877055, 48879259397: NodeNotReady events, Deployments stuck Progressing, kubectl unreachable), so this test's
# cluster.yaml sets components.observability=false (kube-prometheus-stack, Loki, Tempo, Thanos, MinIO, the OTel collector, operator and
# instrumentation, the Argo CD sync alerts). Step 1 renders the full dev profile as well and fails unless the slim render drops
# exactly the apps in apps.py's LEFT_OUT, and prints them, so the omission is never silent. Every app that remains is judged as
# before, except that step 2b installs the Prometheus Operator CRDs and the observability namespace they write to (no pods).
# Render tests cover the observability templates (docs/fresh-cluster.md). FRESH_OBSERVABILITY=true keeps the stack.
#
# Needs: docker, kind, kubectl, argocd, helm, yq, jq, git, curl, openssl, python3 with PyYAML. Writes under FRESH_WORK
# (default ${RUNNER_TEMP:-/tmp}/fresh-cluster). Exit status: 0 only when every app passed and every route call succeeded.
set -euo pipefail

APRON="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HERE="${APRON}/tests/fresh-cluster"
NAME="${FRESH_NAME:-fresh-dev}"
OWNER="${FRESH_SCM_OWNER:-jfillman}"   # whose public repos and charts (airframe, glidepath, clearance) the render reads
WORK="${FRESH_WORK:-${RUNNER_TEMP:-/tmp}/fresh-cluster}"
TIMEOUT="${FRESH_TIMEOUT:-2700}"
DROP="${FRESH_DROP:-}"
PORT="${FRESH_GIT_PORT:-8443}"
REPO="${WORK}/repo"
SERVE="${WORK}/serve"
CTX="${NAME}"

T0="$(date +%s)"
step() { echo; echo "== $* [+$(( $(date +%s) - T0 ))s]"; }
die() { echo "fresh-cluster: $*" >&2; exit 1; }
kc() { kubectl --context "${CTX}" "$@"; }

# The test owns its cluster: it runs only on a GitHub runner, and refuses a kind cluster or kubectl context of its name that
# it did not create, so it can never install into, or plant Secrets in, a cluster someone else's kubeconfig points at.
[ "${GITHUB_ACTIONS:-}" = true ] || die "GitHub Actions only (.github/workflows/fresh-cluster.yaml): it installs the whole dev profile"
if kind get clusters 2>/dev/null | grep -qx "${NAME}" || kubectl config get-contexts -o name 2>/dev/null | grep -qx "${NAME}"; then
  die "a kind cluster or kubectl context named ${NAME} already exists: this test only uses a cluster it creates"
fi

step "1. render ${NAME} (dev profile, kind runtime)"
mkdir -p "${REPO}" "${SERVE}/fresh-cluster"
# kind joins the docker network named kind when it exists; making it first gives the gateway address the render needs.
docker network inspect kind >/dev/null 2>&1 || docker network create kind >/dev/null
GW="$(docker network inspect kind | jq -r '[.[0].IPAM.Config[] | .Gateway // empty | select(test("^[0-9.]+$"))][0] // empty')"
[ -n "${GW}" ] || die "the kind docker network has no IPv4 gateway"
REPO_URL="https://${GW}:${PORT}/fresh-cluster/gitops-${NAME}"   # apron check wants https://<host>/<owner>/<repo>
TENANTS_URL="https://${GW}:${PORT}/fresh-cluster/gitops-${NAME}-tenants"
OBSERVABILITY="${FRESH_OBSERVABILITY:-false}"
cluster_yaml() { # cluster_yaml [extra new_cluster.py flags]: this test's cluster.yaml on stdout
  python3 "${APRON}/hack/new_cluster.py" --profile dev --name "${NAME}" --runtime kind --set clearance.productDomain=clearance.hangar.io \
    --repo-url "${REPO_URL}" --tenants-repo "${TENANTS_URL}" --scm-owner "${OWNER}" --tower-cluster "${NAME}" \
    --set "clearance.feedReaders=[{principal: fresh-remote/clearance-system/clearance-argocd-agent, cluster: fresh-remote}]" \
    --set "autopilot.gateway.go={brokerUrl: 'http://cdevents-broker-auth.platform-system.svc:8080', githubOwners: [${OWNER}], airframeUpperClusters: [${NAME}], agentXRs: {namespaces: [autopilot-runs]}, plainHttp: {glidepath: true, broker: true, logs: true, catalog: true}, egress: {enabled: false}}" "$@"
}
if [ "${OBSERVABILITY}" = true ]; then
  cluster_yaml >"${REPO}/cluster.yaml"
else
  # Left out on purpose (header; docs/fresh-cluster.md): the switch is the profile's own component, nothing in templates/ changes.
  cluster_yaml --set components.observability=false >"${REPO}/cluster.yaml"
fi
python3 "${APRON}/hack/render.py" --cluster "${REPO}/cluster.yaml" >"${WORK}/render.log"
sed -n 1p "${WORK}/render.log"
if [ "${OBSERVABILITY}" != true ]; then
  # Say what is not tested, and fail if the switch drops anything else (or stops dropping something): render the full profile aside.
  FULL="${WORK}/full-render"
  mkdir -p "${FULL}"
  cluster_yaml >"${FULL}/cluster.yaml"
  python3 "${APRON}/hack/render.py" --cluster "${FULL}/cluster.yaml" >"${WORK}/render-full.log"
  echo "left out of this run (components.observability=false; runner capacity, docs/fresh-cluster.md):"
  python3 "${HERE}/apps.py" leftout "${FULL}" "${REPO}" || die "the apps the observability switch drops are not apps.py's LEFT_OUT"
fi
if [ -n "${DROP}" ]; then
  [ -d "${REPO}/${DROP}" ] || die "FRESH_DROP=${DROP}: no such rendered directory"
  rm -r "${REPO:?}/${DROP}"
  echo "negative run: removed ${DROP} from the render"
fi

BARE="${SERVE}/fresh-cluster/gitops-${NAME}"
publish() { # commit the cluster repo and update the served bare repo
  git -C "${REPO}" add -A
  git -C "${REPO}" -c user.name=fresh-cluster -c user.email=fresh-cluster@invalid commit -q -m "$1" || true
  if [ -d "${BARE}" ]; then git -C "${REPO}" push -q "${BARE}" main; else git clone -q --bare "${REPO}" "${BARE}"; fi
}
git -C "${REPO}" init -q -b main
publish "render ${NAME}"
T="${WORK}/tenants"
mkdir -p "${T}"
git -C "${T}" init -q -b main
echo "# ${NAME} tenants (fresh-cluster test)" >"${T}/README.md"
git -C "${T}" add README.md
git -C "${T}" -c user.name=fresh-cluster -c user.email=fresh-cluster@invalid commit -q -m tenants || true
[ -d "${BARE}-tenants" ] || git clone -q --bare "${T}" "${BARE}-tenants"
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=fresh-cluster-git" -addext "subjectAltName=IP:${GW}" \
  -keyout "${WORK}/git.key" -out "${WORK}/git.crt" 2>/dev/null
python3 "${HERE}/git_http.py" --root "${SERVE}" --port "${PORT}" --cert "${WORK}/git.crt" --key "${WORK}/git.key" \
  >"${WORK}/git-http.log" 2>&1 &
echo "$!" >"${WORK}/git-http.pid"
for _ in 1 2 3 4 5 6 7 8 9 10; do GIT_SSL_NO_VERIFY=1 git ls-remote "${REPO_URL}" >/dev/null 2>&1 && break; sleep 1; done
GIT_SSL_NO_VERIFY=1 git ls-remote "${REPO_URL}" refs/heads/main

# The runner, not the render: some GitHub runners have a listener of their own on 127.0.0.2:443, and kind's default (every
# address) cannot publish 443 beside it (runs 51780280099 and 51831590639). This test reaches the cluster at 127.0.0.1 only.
yq -i '(.nodes[].extraPortMappings[] | .listenAddress) = "127.0.0.1"' "${REPO}/hack/kind-config.yaml"
publish "kind ports on 127.0.0.1 only (CI runner)"

# Capacity, not the render: the dev profile requests about 11 CPUs (one 11-CPU lab node ran at 99%), and a GitHub runner has
# 4. Each kind node reports the runner's CPUs, so FRESH_WORKERS worker nodes (default 3) let the scheduler place what the
# render asks for. Only the kind config's node list changes; nothing Argo CD syncs does.
WORKERS="${FRESH_WORKERS:-3}"
if [ "${WORKERS}" -gt 0 ]; then
  for _ in $(seq 1 "${WORKERS}"); do yq -i '.nodes += [{"role": "worker"}]' "${REPO}/hack/kind-config.yaml"; done
  publish "${WORKERS} kind workers (CI capacity)"
  echo "kind config: $(yq '.nodes | length' "${REPO}/hack/kind-config.yaml") nodes"
fi

# Capacity, part two (I-8): on the 4-CPU runner the platform Argo CD's repo-server is starved while ~100 apps render at once, and
# its git and render calls hit their stock deadlines (run 48740267015: "DeadlineExceeded", "Failed to checkout FETCH_HEAD",
# apps stuck at ComparisonError until the 2700s wait ran out). A slow runner is not a product defect, so only this test's copy
# of the platform install.yaml changes (the render in templates/ and every profile are untouched): longer git, exec and
# repo-server call deadlines, and the repo-server's parallelism 2, the value argocd.light already uses, so the builds queue
# instead of thrashing. No pass/fail criterion below changes. The apps instance (argocd-apps) is left alone: its configuration
# is a chart value its own self-healing Application owns, and none of the failing apps are read by it.
# What the logs measured, and what they did not (run 48740267015, job "fresh cluster syncs (dev profile on kind)"):
#   07:57:29.9Z  deployment.apps/argocd-repo-server serverside-applied (the repo-server's start; step 2)
#   08:25:18.9Z  "== 6. every Argo CD app Synced and Healthy (up to 2700s)"
#   09:10:35.5Z  "timed out after 2700s"; infisical: "ComparisonError: Failed to load target state: failed to generate manifest
#                for source 1 of 1: rpc error: code = DeadlineExceeded desc = context deadline exceeded"
#   09:10:40.4Z  glidepath-catalog, glidepath-control-plane, rekor: "Failed to checkout FETCH_HEAD: ... `git checkout --force
#                FETCH_HEAD` failed exit status 128"
#   09:10:48.2Z  argocd/argocd-repo-server-dcd7d5cc4-64tv5 "Readiness probe failed: ... context deadline exceeded"
# Neither the repo-server's ready time nor any manifest-generation duration was logged, so the values below are not fitted to
# a measured time: they are 4-20x the stock deadlines (git request 15s, exec 90s, repo-server wait 60s) chosen to clear a
# starved runner, and the three runs on apron#372 are the evidence they suffice.
INSTALL="${REPO}/01-argocd-platform/install.yaml"
[ "$(grep -c '^  reposerver.repo.cache.expiration: 3m$' "${INSTALL}")" = 1 ] || die "argocd-cmd-params-cm anchor not found once in ${INSTALL}"
[ "$(grep -c '^        - name: ARGOCD_GIT_REQUEST_TIMEOUT$' "${INSTALL}")" = 1 ] || die "repo-server env anchor not found once in ${INSTALL}"
awk '
  /^  reposerver.repo.cache.expiration: 3m$/ {
    print
    print "  reposerver.git.request.timeout: \"120s\""
    print "  reposerver.parallelism.limit: \"2\""
    print "  controller.repo.server.timeout.seconds: \"300\""
    print "  server.repo.server.timeout.seconds: \"300\""
    next }
  /^        - name: ARGOCD_GIT_REQUEST_TIMEOUT$/ { print "        - name: ARGOCD_EXEC_TIMEOUT"; print "          value: 300s" }
  { print }' "${INSTALL}" >"${INSTALL}.new" && mv "${INSTALL}.new" "${INSTALL}"
publish "Argo CD timeouts and repo-server parallelism for the slow runner (CI capacity)"
echo "argocd repo-server: git request timeout 120s, exec timeout 300s, parallelism 2; controller and server wait 300s"

# The registry, not the render: nothing syncs before both Argo CD instances have Redis, and the nights of 2026-12-24 and 12-26 ended
# there (Amazon's public registry answered the runner's pull with 429 Too Many Requests on the first; ImagePullBackOff on the
# second). So the runner pulls both images, with retries and Docker Hub as the second source, before a cluster exists, and step 2 loads them into the kind nodes. An
# image that cannot be pulled ends the test here, by name. install.yaml says imagePullPolicy Always, which asks the registry on
# every start even when the node has the image, so this test's copy says IfNotPresent; what Apron ships keeps Always.
step "1b. Argo CD's Redis images"
REDIS_IMAGES="$(python3 "${HERE}/redis_images.py" "${REPO}")" || die "could not read the Redis images from the render"
for image in ${REDIS_IMAGES}; do "${HERE}/pull-image.sh" "${image}" || die "Redis image ${image} cannot be pulled: Argo CD cannot start"; done
yq -i '(select(.kind == "Deployment" and .metadata.name == "argocd-redis") | .spec.template.spec.containers[] | select(.name == "redis") | .imagePullPolicy) = "IfNotPresent"' "${INSTALL}"
[ "$(yq 'select(.kind == "Deployment" and .metadata.name == "argocd-redis") | .spec.template.spec.containers[] | select(.name == "redis") | .imagePullPolicy' "${INSTALL}")" = IfNotPresent ] \
  || die "argocd-redis's imagePullPolicy was not changed in ${INSTALL}"
publish "Argo CD's Redis from the node's copy (CI registry limits)"

# Peak memory and CPU of the runner and of each kind node, every 20s (the workflow's diagnostics step summarises it).
bash "${HERE}/sample.sh" "${WORK}/samples.tsv" 20 >"${WORK}/sampler.log" 2>&1 &
SAMPLER=$!
trap 'kill "${SAMPLER}" 2>/dev/null || true' EXIT

step "2. apron up (cluster, Calico, Argo CD; stops at the hand-planted Secrets)"
"${APRON}/apron" up --out "${REPO}" --yes
# Right after the install: a Redis pod that already asked the registry and failed starts from the loaded copy on its next try.
# Not `kind load`: it imports with --all-platforms, and the runner's Docker holds only its own platform's layers ("content digest
# not found", run 52056777370). This is the same import for the node's platform; crictl then shows that the kubelet sees the image.
for image in ${REDIS_IMAGES}; do
  docker save "${image}" -o "${WORK}/image.tar" || die "could not save ${image}"
  for node in $(kind get nodes --name "${NAME}"); do
    docker exec --privileged -i "${node}" ctr --namespace=k8s.io images import --digests --snapshotter=overlayfs - <"${WORK}/image.tar" >/dev/null \
      || die "could not import ${image} into ${node}"
    # "no such image" right after a good import, on one node in each job of run 52062911663. Taken for a delay until a log shows it:
    # hence the line when it took more than one try, and what the node does list when it never came.
    seen=""
    for i in $(seq 30); do
      if docker exec "${node}" crictl inspecti -q "${image}" >/dev/null 2>&1; then seen="${i}"; break; fi
      sleep 1
    done
    if [ -z "${seen}" ]; then
      echo "redis images that crictl lists on ${node}:" >&2
      docker exec "${node}" crictl images --digests 2>&1 | grep -i redis >&2 || echo "  none" >&2
      die "${node} imported ${image}, but crictl does not list it after 30 tries"
    fi
    [ "${seen}" -eq 1 ] || echo "  ${node} listed ${image} at try ${seen}"
  done
  echo "  loaded ${image} into every kind node"
done
rm -f "${WORK}/image.tar"

if [ "${OBSERVABILITY}" != true ]; then
  # What the apps that remain still need from the stack (runs 48973612105, 48973631388, 48973650022 on apron#379, observability
  # off alone): Prometheus Operator CRDs, which kube-prometheus-stack installs and sloth, autopilot-gateway, tekton-operator and
  # glidepath-control-plane write ServiceMonitor, PodMonitor and PrometheusRule objects against ("no matches for kind PodMonitor"),
  # and the observability namespace (backstage-ingestor-rbac's Role). Installing only those, from the chart version the render pins,
  # costs no pod; every app that remains is judged as before, and nothing here makes an app pass that did not sync.
  step "2b. Prometheus Operator CRDs and the observability namespace (the apps that remain need them; the stack is left out)"
  KPS="$(grep -m1 '^ *targetRevision:' "${FULL}/40-observability/kube-prometheus-stack/application.yaml" | sed 's/.*targetRevision: *//; s/"//g')"
  [ -n "${KPS}" ] || die "no kube-prometheus-stack targetRevision in the full render"
  # One download of the chart (it carries the CRDs) instead of ten files from raw.githubusercontent.com, which answered 503 for
  # 40 seconds and failed run 52101556445. Two hosts publish the same archive; they take turns, three times each.
  CRD_DIR="${WORK}/kps/kube-prometheus-stack/charts/crds/crds"
  for wait in 10 30 0; do
    for src in "oci://ghcr.io/prometheus-community/charts/kube-prometheus-stack" \
               "kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts"; do
      rm -rf "${WORK}/kps"
      # shellcheck disable=SC2086  # src is a chart reference with its flags
      if helm pull ${src} --version "${KPS}" --untar --untardir "${WORK}/kps" >/dev/null; then break 2; fi
      echo "  could not pull kube-prometheus-stack ${KPS} from ${src##* }" >&2
    done
    sleep "${wait}"
  done
  [ -d "${CRD_DIR}" ] || die "no CRDs from kube-prometheus-stack ${KPS}: no source answered, or the chart moved them"
  for crd in alertmanagerconfigs alertmanagers podmonitors probes prometheusagents prometheuses prometheusrules scrapeconfigs servicemonitors thanosrulers; do
    kc apply --server-side --force-conflicts -f "${CRD_DIR}/crd-${crd}.yaml" >/dev/null || die "could not apply the ${crd} CRD"
  done
  kc wait --for=condition=Established --timeout=120s crd/podmonitors.monitoring.coreos.com crd/servicemonitors.monitoring.coreos.com \
    crd/prometheusrules.monitoring.coreos.com >/dev/null
  kc get namespace observability >/dev/null 2>&1 || kc create namespace observability >/dev/null
  echo "  Prometheus Operator CRDs from kube-prometheus-stack ${KPS} (10, no pods) and namespace observability"
fi

step "3. hand-planted Secrets (throwaway values, made here)"
VALUES="$(python3 "${APRON}/hack/render.py" --cluster "${REPO}/cluster.yaml" --print-values)"
DOMAIN="$(jq -r .domain <<<"${VALUES}")"
plant() { # plant NAMESPACE NAME [--from-literal=k=v]...: create once, never print the values
  local ns="$1" n="$2"; shift 2
  kc get namespace "${ns}" >/dev/null 2>&1 || kc create namespace "${ns}" >/dev/null
  if kc -n "${ns}" get secret "${n}" >/dev/null 2>&1; then echo "  exists ${ns}/${n}"; return; fi
  kc -n "${ns}" create secret generic "${n}" "$@" >/dev/null
  echo "  planted ${ns}/${n}"
}
while IFS=$'\t' read -r ns n; do
  case "${n}" in
    argocd-repo-creds-*)
      # Every repo this render reads is public or served here, so the credential matches no URL Argo CD fetches.
      plant "${ns}" "${n}" --from-literal=type=git --from-literal=url=https://fresh-cluster.invalid/ \
        --from-literal=username=fresh-cluster --from-literal="password=$(openssl rand -hex 16)"
      kc -n "${ns}" label secret "${n}" argocd.argoproj.io/secret-type=repo-creds --overwrite >/dev/null ;;
    infisical-secrets)
      plant "${ns}" "${n}" --from-literal="ENCRYPTION_KEY=$(openssl rand -hex 16)" \
        --from-literal="AUTH_SECRET=$(openssl rand -base64 32)" --from-literal="SITE_URL=http://infisical.${DOMAIN}" ;;
    infisical-bootstrap-credentials)
      plant "${ns}" "${n}" --from-literal=INFISICAL_ADMIN_EMAIL=fresh-cluster@example.com \
        --from-literal="INFISICAL_ADMIN_PASSWORD=$(openssl rand -base64 24)" --from-literal=INFISICAL_ADMIN_ORGANIZATION=hangar ;;
    *) die "no throwaway value for bootstrap Secret ${ns}/${n}: add it to tests/fresh-cluster/run.sh" ;;
  esac
done < <(jq -r '.bootstrapSecrets[] | [.namespace, .name] | @tsv' <<<"${VALUES}")
repo_secrets() { # the served repos, for one Argo CD instance's namespace
  local ns="$1"
  kc -n "${ns}" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: fresh-cluster-repo
  labels: {argocd.argoproj.io/secret-type: repository}
stringData: {type: git, url: "${REPO_URL}", insecure: "true"}
---
apiVersion: v1
kind: Secret
metadata:
  name: fresh-cluster-tenants-repo
  labels: {argocd.argoproj.io/secret-type: repository}
stringData: {type: git, url: "${TENANTS_URL}", insecure: "true"}
EOF
  echo "  served repos: Repository Secrets in ${ns}"
}
repo_secrets argocd
# The broker (cdevents-broker-auth) mounts platform-system/github-app-creds without `optional`. The chart fills it from an
# ExternalSecret reading Infisical, whose project and machine identity a person creates by hand after the install
# (docs/after-up.md), so on a cluster that has never had them the Secret does not exist, both broker pods wait in
# ContainerCreating on the mount and the Deployment misses its progress deadline (I-99). Throwaway values stand in for the
# GitHub App's id and key, as for the Secrets above. The broker parses the key at startup and exits if it is not a PEM
# RSA key (glidepath broker/internal/githubapp LoadCreds), so the stand-in is a real key made here that no App knows.
APP_KEY="${WORK}/github-app-throwaway.pem"
openssl genrsa -out "${APP_KEY}" 2048 2>/dev/null
plant platform-system github-app-creds --from-literal="github-application-id=$(shuf -i 100000-999999 -n 1)" \
  --from-file="github-private-key=${APP_KEY}"
rm -f "${APP_KEY}"

step "4. apron up again (the root app-of-apps) and the cluster's own fleet record"
"${APRON}/apron" up --out "${REPO}" --yes
"${APRON}/apron" fleet add --from "${REPO}" --fleet "${REPO}/clusters.yaml"
publish "fleet record ${NAME}"

step "5a. the AgentRun reaper before its CRD exists"
# The reaper's CronJob syncs with the root, the AgentRun CRD only once Crossplane (a manual sync, next) runs the catalog's
# XRD. A run started now must succeed and reap nothing (templates/55-autopilot/agentrun-reaper/reaper.yaml).
REAPER_EARLY="no run was started before the CRD existed"
for _ in $(seq 1 30); do kc -n autopilot-system get cronjob agentrun-reaper >/dev/null 2>&1 && break; sleep 10; done
if kc get --raw /apis/catalog.hangar.io/v1alpha1 2>/dev/null | grep -q '"name":"agentruns"'; then
  echo "  agentruns is already served: no early run"
elif kc -n autopilot-system create job reaper-before-crds --from=cronjob/agentrun-reaper >/dev/null; then
  # Judged now: the Job is the CronJob's (an owner reference), so its history limit prunes it at the next scheduled run.
  if kc -n autopilot-system wait --for=condition=complete job/reaper-before-crds --timeout=240s >/dev/null 2>&1; then
    REAPER_EARLY=ok
    echo "  ok   reaper-before-crds succeeded: $(kc -n autopilot-system logs job/reaper-before-crds 2>/dev/null | tail -n 1)"
  else
    REAPER_EARLY="reaper-before-crds did not complete in 240s: $(kc -n autopilot-system logs job/reaper-before-crds 2>/dev/null | tail -n 3)"
    echo "  FAIL ${REAPER_EARLY}"
  fi
else
  echo "  could not start a reaper run (no CronJob agentrun-reaper)"
fi

step "5. manual syncs, in docs/after-up.md's order"
SYNC_T0="$(date +%s)"
PORT_FAILED=""
kubectl config set-context "${CTX}" --namespace argocd >/dev/null
for _ in $(seq 1 60); do kc get namespace argocd-apps >/dev/null 2>&1 && break; sleep 10; done
if kc get namespace argocd-apps >/dev/null 2>&1; then repo_secrets argocd-apps; else echo "  no argocd-apps namespace after 10 minutes"; fi
for app in $(python3 "${HERE}/apps.py" manual "${REPO}"); do
  for _ in $(seq 1 60); do kc -n argocd get application "${app}" >/dev/null 2>&1 && break; sleep 10; done
  echo "  sync ${app}"
  # Each argocd --core call is bounded by timeout(1) as well: on run e0f7fa1 one never returned despite its own --timeout
  # (the in-process port-forward), and the job hung for two hours. On the nightly 48879259397 the same happened again (no output for
  # 100 minutes after the last "sync"), so the bound is now `timeout -k`: TERM, then KILL 15s later if the CLI ignores it. The CLI picks a
  # free local port for that port-forward and binds it a moment later, so another process can take it ("bind: address already in
  # use", argo-rollouts on that run, never synced): that failure, and only that one, is retried.
  synced=0; port_taken=0
  for attempt in 1 2 3; do
    if timeout -k 15 120 argocd app sync "${app}" --core --kube-context "${CTX}" --async >/dev/null 2>"${WORK}/sync-${app}.err"; then synced=1; break; fi
    grep -q "address already in use" "${WORK}/sync-${app}.err" || break
    port_taken=${attempt}
    echo "    argocd app sync ${app}: local port taken, retrying (${attempt}/3)"; sleep 5
  done
  if [ "${synced}" != 1 ]; then
    echo "    argocd app sync ${app} failed: $(head -c 400 "${WORK}/sync-${app}.err")"
    # Retries spent on a taken local port: the app was never synced, so fail the run for that, by name (step 6 reports it).
    [ "${port_taken}" = 3 ] && PORT_FAILED="${PORT_FAILED:-} ${app}"
    continue
  fi
  timeout -k 15 330 argocd app wait "${app}" --core --kube-context "${CTX}" --operation --timeout 300 >/dev/null 2>&1 \
    || echo "    ${app}: its sync did not finish in 300s (the final check reports it)"
done

step "6. every Argo CD app Synced and Healthy (up to ${TIMEOUT}s)"
rc=0
if [ -n "${PORT_FAILED}" ]; then
  echo "  FAIL never synced, the argocd CLI's local port was taken on all 3 tries:${PORT_FAILED}"
  rc=1
fi
# This test has no secret provider (no Infisical project or machine identity: a person makes them by hand), so the ClusterSecretStore
# never becomes Ready and the apps that wait on its ExternalSecrets stay unhealthy. Say so, and let apps.py excuse exactly the
# listed ones (SECRET_STORE_DEPENDENT, printing each); if the store is Ready, nothing is excused.
store_ready="$(timeout 60 kubectl --context "${CTX}" --request-timeout=30s get clustersecretstore platform-secret-store -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
echo "  ClusterSecretStore platform-secret-store Ready=${store_ready:-absent}"
nostore=()
[ "${store_ready}" = True ] || nostore=(--no-secret-store)
if ! python3 "${HERE}/apps.py" wait --render "${REPO}" --context "${CTX}" --timeout "${TIMEOUT}" --failed-out "${WORK}/failed" "${nostore[@]}"; then
  rc=1
  # Argo CD 3 keeps resource health out of the Application object, so the resources that are not Healthy come from the CLI.
  echo "resources not Healthy, per failing app:"
  while read -r app; do
    timeout -k 15 60 argocd app get "${app}" --core --kube-context "${CTX}" 2>/dev/null \
      | awk -v a="${app}" '/Degraded|Progressing|Missing|Suspended|Unknown|SyncFailed/ && !/^(Health Status|Sync Status|Name|Project)/ {print "  " a ": " $0}' \
      | head -n 8 || true
  done <"${WORK}/failed"
fi

echo "  sync phase (steps 5 and 6): $(( $(date +%s) - SYNC_T0 ))s, rc=${rc}"

step "6b. the two objects the OPS-4 card names"
cat_state="$(kc -n argocd get application glidepath-catalog -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null || true)"
broker_state="$(kc -n platform-system get deployment cdevents-broker-auth -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || true)"
echo "  glidepath-catalog: ${cat_state:-absent} (want Synced/Healthy); cdevents-broker-auth Available=${broker_state:-absent} (want True)"
[ "${cat_state}" = Synced/Healthy ] || { echo "  FAIL glidepath-catalog is not Synced/Healthy"; rc=1; }
[ "${broker_state}" = True ] || { echo "  FAIL cdevents-broker-auth is not Available"; rc=1; }

step "6c. one repo-creds Secret per Argo CD namespace, none sharing a URL (OPS-1)"
# The hand-planted credential is the only one here: the GitHub App credential needs the real secret store, which this cluster has
# not got, so it never becomes Ready and apron up keeps nothing it could retire. Two Secrets in one namespace would be the bug.
python3 "${APRON}/hack/check_repo_creds.py" --context "${CTX}" --max-per-namespace 1 || rc=1

step "7. the remote gate's routes on clearance.${DOMAIN}"
bash "${HERE}/gate-routes.sh" "${CTX}" "${DOMAIN}" || rc=1

step "8. the reaper left no failed Job"
if [ "${REAPER_EARLY}" = ok ]; then
  echo "  ok   the run before the CRD succeeded (step 5a)"
else
  echo "  FAIL step 5a: ${REAPER_EARLY}"
  rc=1
fi
failed="$(kc -n autopilot-system get jobs -o json | jq -r '.items[] | select(.metadata.name | test("^(agentrun-reaper|reaper-before-crds)"))
  | select(any(.status.conditions[]?; .type == "Failed" and .status == "True")) | .metadata.name' || echo "(could not list Jobs)")"
if [ -z "${failed}" ]; then
  echo "  ok   no failed reaper Job ($(kc -n autopilot-system get jobs -o name | grep -c reaper || true) reaper Jobs in history)"
else
  echo "  FAIL failed reaper Jobs: ${failed}"
  rc=1
fi
exit "${rc}"
