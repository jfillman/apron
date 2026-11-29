# tests/cases/62-multiarch-check.sh (see tests/run.sh)
# group: policy
# secs: 2
echo "== 62. hack/check_multiarch.py: an image pinned by digest must list linux/amd64 and linux/arm64 (AW-4; no network, fixture manifests)"
if out="$(python3 tests/multiarch/test_check_multiarch.py 2>&1)"; then
  ok "multi-arch check (an amd64-only fixture image fails, every pin form is collected): $(grep -E '^Ran ' <<<"${out}")"
else
  bad "multi-arch check: $(grep -E 'FAIL|Error' <<<"${out}" | head -5)"
fi
