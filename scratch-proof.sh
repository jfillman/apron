#!/usr/bin/env bash
# Grafana first, its Secret later; then sync again, delete the Secret, replace the pod. Prints no password, only hashes.
set -euo pipefail
D=templates/40-observability/kube-prometheus-stack; N="kubectl -n observability"
kind create cluster --wait 90s
kubectl create ns observability
python3 - "$D/application.yaml" > /tmp/v.yaml <<'PY'
import re, sys, yaml
t = "\n".join(l for l in open(sys.argv[1]).read().split("\n") if not l.startswith("#@"))
v = yaml.safe_load(re.sub(r"@@\w+@@", "x", t))["spec"]["source"]["helm"]["valuesObject"]
g = v["grafana"]; assert g["admin"] == {"existingSecret": "grafana-admin"} and g["enabled"] is True
g["serviceMonitor"] = {"enabled": False}
off = {"enabled": False}
print(yaml.safe_dump({"grafana": g, "crds": off, "prometheus": off, "alertmanager": off, "prometheusOperator": off, "kubeStateMetrics": off,
  "nodeExporter": off, "defaultRules": {"create": False}, "kubernetesServiceMonitors": off}))
PY
CV="$(sed -n 's/^    targetRevision: //p' $D/application.yaml | head -1)"
helm template kube-prometheus-stack kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts --version "$CV" -n observability -f /tmp/v.yaml > /tmp/g.yaml
kubectl apply -n observability -f /tmp/g.yaml | grep -iE 'deployment|secret' || true
reason() { $N get pods -l app.kubernetes.io/name=grafana -o json | jq -r '[.items[]|.status.containerStatuses[]?|.state.waiting.reason//"running"]|unique|join(",")'; }
for i in $(seq 60); do r="$(reason)"; [[ "$r" == *CreateContainerConfigError* ]] && break; sleep 5; done
echo "1. without the Secret: $r"; [[ "$r" == *CreateContainerConfigError* ]]
P0="$($N get pods -l app.kubernetes.io/name=grafana -o jsonpath='{.items[0].metadata.uid}')"
helm install external-secrets external-secrets --repo https://charts.external-secrets.io --version "$(sed -n 's/^    targetRevision: //p' templates/10-crds-operators/external-secrets/application.yaml | head -1)" -n external-secrets --create-namespace --wait >/dev/null
for i in $(seq 12); do kubectl apply -f $D/grafana-admin-secret.yaml && break; sleep 5; done
$N wait externalsecret/grafana-admin --for=condition=Ready --timeout=90s
$N rollout status deploy/kube-prometheus-stack-grafana --timeout=240s
P1="$($N get pods -l app.kubernetes.io/name=grafana -o jsonpath='{.items[0].metadata.uid}')"
[ "$P0" = "$P1" ] && echo "2. the same pod started by itself once the Secret existed"
pw() { $N get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d; }
h() { pw | sha256sum | cut -c1-12; }
login() { printf 'user = "admin:%s"\n' "$1" | curl -s -o /dev/null -w '%{http_code}' -K - http://127.0.0.1:3000/api/org; }
fwd() { $N port-forward svc/kube-prometheus-stack-grafana 3000:80 >/dev/null 2>&1 & F=$!; for i in $(seq 30); do curl -sf http://127.0.0.1:3000/api/health >/tmp/health && return; sleep 1; done; return 1; }
fwd; echo "3. health: $(jq -c '{version,database}' /tmp/health)"; A="$(login "$(pw)")"; B="$(login prom-operator)"; echo "   login with the generated password: $A, with the old fixed one: $B"; [ "$A" = 200 ] && [ "$B" = 401 ]
H1="$(h)"; OLD="$(pw)"
$N annotate externalsecret grafana-admin force-sync="$(date +%s)" --overwrite >/dev/null; kubectl apply -f $D/grafana-admin-secret.yaml >/dev/null; $N patch externalsecret grafana-admin --type merge -p '{"spec":{"refreshInterval":"30m"}}' >/dev/null; sleep 20
H2="$(h)"; echo "4. synced again and spec changed: password unchanged: $([ "$H1" = "$H2" ] && echo yes || echo NO)"; [ "$H1" = "$H2" ]
$N delete secret grafana-admin >/dev/null; for i in $(seq 30); do $N get secret grafana-admin >/dev/null 2>&1 && break; sleep 2; done
H3="$(h)"; echo "5. Secret deleted: a new one after ~$((i*2)) s, password differs: $([ "$H1" != "$H3" ] && echo yes || echo NO)"; [ "$H1" != "$H3" ]
echo "   running pod: new password $(login "$(pw)"), previous password $(login "$OLD")"
kill $F; $N rollout restart deploy/kube-prometheus-stack-grafana >/dev/null; $N rollout status deploy/kube-prometheus-stack-grafana --timeout=180s; sleep 3
$N wait pod -l app.kubernetes.io/name=grafana --for=condition=Ready --timeout=60s >/dev/null || true; for i in $(seq 30); do [ "$($N get pods -l app.kubernetes.io/name=grafana --no-headers | wc -l)" = 1 ] && break; sleep 2; done
fwd; A="$(login "$(pw)")"; B="$(login "$OLD")"; echo "6. after rollout restart: new password $A, previous password $B"; [ "$A" = 200 ] && [ "$B" = 401 ]
kill $F; echo "PROOF DONE"
