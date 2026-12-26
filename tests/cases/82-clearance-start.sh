# tests/cases/82-clearance-start.sh (see tests/run.sh)
# group: policy
# secs: 3
echo "== 82. tests/clearance-start: how the start check judges the core and the observer rules (a stub in docker's place; the check itself runs in .github/workflows/clearance-start.yaml)"
if out="$(python3 tests/clearance-start/test_run.py 2>&1)"; then
  ok "a refusal, an early end, a missing bundle and a core that is late all fail: $(grep -E '^Ran ' <<<"${out}")"
else
  bad "clearance start check: $(grep -E 'FAIL|Error' <<<"${out}" | head -5)"
fi
