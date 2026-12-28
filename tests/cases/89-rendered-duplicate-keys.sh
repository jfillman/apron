# tests/cases/89-rendered-duplicate-keys.sh (see tests/run.sh)
# group: render
# secs: 25
# needs: lab eks
echo "== no rendered manifest sets the same key twice in one mapping (case 61 covers cluster.yaml, the input)"
if [ "${HAVE_YAML}" = true ]; then
  # The exit code counts too: a checker that crashes prints nothing on stdout.
  rc=0; out="$(python3 tests/rendered_dup_keys.py "${LAB}/dev" "${LAB}/prod" "${K}/dev" "${K}/prod" "${K}/man" 2>"${TMP}/rendered-dup-err")" || rc=$?
  [ "${rc}" -eq 0 ] && [ -z "${out}" ] && ok "rendered dup keys: none in the lab and EKS renders ($(cat "${TMP}/rendered-dup-err"))" \
    || bad "rendered dup keys (exit ${rc}): ${out} $(tail -1 "${TMP}/rendered-dup-err")"
  # Negatives: each bad render dir stands beside a good one, and is refused for its own reason.
  NEG="${TMP}/rendered-dup-neg"; rm -rf "${NEG}"; mkdir -p "${NEG}"/{good,dup,text,bytes,empty,comment,inline,chart/chart/templates}
  printf 'a: 1\n---\nspec:\n  dex: {enabled: false}\n' >"${NEG}/good/x.yaml"
  printf 'a: 1\n---\nspec:\n  dex: {enabled: false}\n  dex: {enabled: true}\n' >"${NEG}/dup/x.yaml"
  printf 'kind: Application\nspec:\n  source:\n    helm:\n      values: |\n        a: 1\n        a: 2\n' >"${NEG}/text/x.yaml"
  printf 'a: "\xff"\n' >"${NEG}/bytes/x.yaml"
  printf '# nothing here\n---\n' >"${NEG}/comment/x.yaml"
  printf 'a: 1\n--- {b: 1, b: 2}\n' >"${NEG}/inline/x.yaml"
  printf '{{ if .Values.x }}\na: 1\na: 2\n{{ end }}\n' >"${NEG}/chart/chart/templates/x.yaml"
  printf 'a: 1\na: 2\n' >"${NEG}/chart/chart/values.yaml"
  python3 tests/rendered_dup_keys.py "${NEG}/good" >/dev/null 2>&1 && ok "rendered dup keys: a clean render passes" || bad "rendered dup keys: a clean render was refused"
  rendered_refused() { # rendered_refused LABEL DIR TEXT
    local o r=0
    o="$(python3 tests/rendered_dup_keys.py "${NEG}/good" "${NEG}/$2" 2>&1)" || r=$?
    [ "${r}" -ne 0 ] && grep -qF -- "$3" <<<"${o}" && ok "rendered dup keys: $1 is refused" || bad "rendered dup keys: $1 (exit ${r}): ${o}"
  }
  rendered_refused "a duplicate in a file's second document" dup "x.yaml:5: duplicate key 'dex' (first set at line 4"
  rendered_refused "a duplicate in Helm values written as text" text "(helm.values, its own line numbers):2: duplicate key 'a'"
  rendered_refused "a file that is not UTF-8" bytes "bytes:x.yaml: not readable"
  rendered_refused "a duplicate on the document marker's line" inline "x.yaml:2: duplicate key 'b'"
  rendered_refused "a duplicate in a chart's values.yaml" chart "chart/values.yaml:2: duplicate key 'a'"
  rendered_refused "a render dir with only comments" comment "no YAML document found"
  rendered_refused "an empty render dir" empty "no YAML document found"
  rendered_refused "a missing render dir" missing "no YAML document found"
else
  ok "rendered dup keys: skipped (no PyYAML)"
fi
