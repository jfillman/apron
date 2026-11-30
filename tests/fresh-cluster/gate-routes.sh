#!/usr/bin/env bash
# tests/fresh-cluster/gate-routes.sh CONTEXT DOMAIN - the remote Argo CD gate's calls, through the Gateway (AW-5).
#
# A protected cluster's CMP registers each render's change with POST /v1/clearances on clearance.<domain>, and its PreSync
# wait Job reads it back (GET /v1/clearances/{id}) and long-polls GET /v1/clearances/{id}/wait. apron#311 routed those
# three on the gate host (55-clearance/clearance-config/routes.yaml, under clearance.feedReaders); before it each one
# 404'd at the Gateway and a remote gate failed closed. This makes the same three calls, from the runner, through the
# kind host port that reaches Traefik, as a verifier the core accepts (app-*-cicd/pipeline-runner, CLEARANCE_VERIFIERS):
# a service account made here, whose token is minted per call (audience clearance, 10 minutes) and never printed.
#
# Exit 1 unless the POST answers 2xx with a change id and both reads answer 200.
set -euo pipefail
CTX="$1"; DOMAIN="$2"
HOST="clearance.${DOMAIN}"
# The verifier-app binding (DG-VERIFIER-APP) lets app-<app>-cicd/pipeline-runner register changes for <app> only, so the
# namespace's app and the registered app below must be the same.
APP=fresh
NS=app-${APP}-cicd
kc() { kubectl --context "${CTX}" "$@"; }
kc get namespace "${NS}" >/dev/null 2>&1 || kc create namespace "${NS}" >/dev/null
kc -n "${NS}" get serviceaccount pipeline-runner >/dev/null 2>&1 || kc -n "${NS}" create serviceaccount pipeline-runner >/dev/null
OUT="$(mktemp -d)"
fail=0

call() { # call METHOD PATH [BODY]: prints the HTTP status; the body lands in ${OUT}/body
  local tok args=(-sS -o "${OUT}/body" -w '%{http_code}' --max-time 70 --resolve "${HOST}:80:127.0.0.1" -X "$1")
  tok="$(kc -n "${NS}" create token pipeline-runner --audience clearance --duration 10m)"
  [ $# -lt 3 ] || args+=(-H 'Content-Type: application/json' --data "$3")
  curl "${args[@]}" -H @- "http://${HOST}$2" <<<"Authorization: Bearer ${tok}" || echo "000"
}

head="$(openssl rand -hex 20)"
body="$(jq -nc --arg app "${APP}" --arg head "${head}" --arg tree "sha256:$(openssl rand -hex 32)" '{app: $app, env: "prod",
  cluster: "fresh-remote", repo: "fresh-cluster/gitops", pr: 1, head: $head, proposer: "user:fresh-cluster",
  proposerKind: "person", owner: "group:default/fresh-cluster", protected: true, treeDigest: $tree,
  paths: ["docs/README.md"], linesChanged: 1, checks: {ci: "pass", provenance: "not-agent", render: "ok"}}')"

code="$(call POST /v1/clearances "${body}")"
id="$(jq -r '.id // empty' "${OUT}/body" 2>/dev/null || true)"
if [[ "${code}" = 2* ]] && [ -n "${id}" ]; then
  echo "  ok   POST /v1/clearances: HTTP ${code}, change ${id}, state $(jq -r '.state // "-"' "${OUT}/body")"
else
  echo "  FAIL POST /v1/clearances: HTTP ${code}: $(head -c 300 "${OUT}/body" 2>/dev/null)"
  exit 1
fi
for path in "/v1/clearances/${id}" "/v1/clearances/${id}/wait?timeout=2"; do
  code="$(call GET "${path}")"
  if [ "${code}" = 200 ] && [ "$(jq -r '.id // .change_id // empty' "${OUT}/body" 2>/dev/null)" != "" ]; then
    echo "  ok   GET ${path}: HTTP 200, state $(jq -r '.state // "-"' "${OUT}/body")"
  else
    echo "  FAIL GET ${path}: HTTP ${code}: $(head -c 300 "${OUT}/body" 2>/dev/null)"
    fail=1
  fi
done
exit "${fail}"
