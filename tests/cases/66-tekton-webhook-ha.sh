# tests/cases/66-tekton-webhook-ha.sh (see tests/run.sh)
# group: render
# secs: 5
# needs: lab eks
echo "== OPS-3: the Tekton Pipelines webhook keeps one pod serving through a restart"
TC="50-glidepath/tekton-operator/tektonconfig.yaml"
PDB="50-glidepath/tekton-operator/webhook-pdb.yaml"
for d in "${K}/dev" "${LAB}/dev"; do
  [ -f "${d}/${TC}" ] || { bad "${d##*/}: no ${TC} rendered (glidepath is enabled in both dev fixtures)"; continue; }
  python3 - "${d}/${TC}" "${d}/${PDB}" <<'PY' && ok "${d##*/}: webhook HPA minReplicas 2 and a PDB with minAvailable 1" || bad "${d##*/}: webhook HA is not rendered"
import sys, yaml
tc = yaml.safe_load(open(sys.argv[1]))
hpa = tc["spec"]["pipeline"]["options"]["horizontalPodAutoscalers"]["tekton-pipelines-webhook"]["spec"]
assert hpa["minReplicas"] == 2 and hpa["maxReplicas"] >= 2, hpa
pdb = yaml.safe_load(open(sys.argv[2]))
assert pdb["kind"] == "PodDisruptionBudget" and pdb["spec"]["minAvailable"] == 1
assert pdb["metadata"]["namespace"] == "tekton-pipelines"
assert pdb["spec"]["selector"]["matchLabels"]["app.kubernetes.io/part-of"] == "tekton-pipelines"
PY
done
