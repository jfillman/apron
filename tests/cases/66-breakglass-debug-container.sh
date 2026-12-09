# tests/cases/66-breakglass-debug-container.sh (see tests/run.sh)
# group: policy
# secs: 24
echo "== 5. policy (30-policy/breakglass tower-breakglass-debug-container against a real kube-apiserver; needs KUBEBUILDER_ASSETS)"
if out="$(python3 tests/policy/test_breakglass_debug_container.py 2>&1)"; then
  ok "breakglass debug container: $(tail -1 <<<"${out}")"
else
  bad "breakglass debug container: $(grep -E 'FAIL|Error|error' <<<"${out}" | head -5)"
fi
echo "== 5. policy (the Kyverno copy, 30-policy/kyverno-policies tower-breakglass-debug-container, as a VAP against a real kube-apiserver; needs KUBEBUILDER_ASSETS)"
if out="$(python3 tests/policy/test_breakglass_debug_container_kyverno.py 2>&1)"; then
  ok "breakglass debug container (Kyverno copy): $(tail -1 <<<"${out}")"
else
  bad "breakglass debug container (Kyverno copy): $(grep -E 'FAIL|Error|error' <<<"${out}" | head -5)"
fi
