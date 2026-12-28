# tests/cases/89-rendered-duplicate-keys.sh (see tests/run.sh)
# group: render
# secs: 25
# needs: lab eks
echo "== no rendered manifest sets the same key twice in one mapping (case 61 covers cluster.yaml, the input)"
if [ "${HAVE_YAML}" = true ]; then
  out="$(python3 tests/rendered_dup_keys.py "${LAB}/dev" "${LAB}/prod" "${K}/dev" "${K}/prod" "${K}/man" 2>"${TMP}/rendered-dup-count")"
  [ -z "${out}" ] && ok "rendered dup keys: none in the lab and EKS renders ($(cat "${TMP}/rendered-dup-count"))" || bad "rendered dup keys: ${out}"
  # Negative: a second block in the second document of a file is refused, with the file's own line number.
  NEG="${TMP}/rendered-dup-neg"; mkdir -p "${NEG}"
  printf 'a: 1\n---\nspec:\n  dex: {enabled: false}\n  dex: {enabled: true}\n' >"${NEG}/x.yaml"
  out="$(python3 tests/rendered_dup_keys.py "${NEG}" 2>/dev/null)" && bad "rendered dup keys: a duplicate was accepted" \
    || { grep -qF "x.yaml:5: duplicate key 'dex' (first set at line 4" <<<"${out}" && ok "rendered dup keys: a duplicate is refused, naming the file and both lines" || bad "rendered dup keys negative: ${out}"; }
else
  ok "rendered dup keys: skipped (no PyYAML)"
fi
