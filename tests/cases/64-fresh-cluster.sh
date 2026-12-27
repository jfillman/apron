# tests/cases/64-fresh-cluster.sh (see tests/run.sh)
# group: render
# secs: 2
# needs: lab
echo "== AW-5: the fresh-cluster test's judge (tests/fresh-cluster/apps.py; the test itself runs in .github/workflows/fresh-cluster.yaml)"
if [ "${HAVE_YAML}" = true ]; then
  if out="$(python3 tests/fresh-cluster/test_apps.py 2>&1)"; then
    ok "fresh-cluster judge: $(grep -E '^Ran ' <<<"${out}")"
  else
    bad "fresh-cluster judge: $(grep -E 'FAIL|Error' <<<"${out}" | head -5)"
  fi
  if out="$(python3 tests/fresh-cluster/test_redis_images.py 2>&1)"; then
    ok "fresh-cluster Redis images: $(grep -E '^Ran ' <<<"${out}")"
  else
    bad "fresh-cluster Redis images: $(grep -E 'FAIL|Error' <<<"${out}" | head -5)"
  fi
  # The judge against this run's dev render: it finds the root, the namespace app bug 2 needed, and the manual apps in
  # docs/after-up.md's order.
  decl="$(python3 tests/fresh-cluster/apps.py expected "${LAB}/dev")"
  grep -qx 'hangar-dev-root' <<<"${decl}" && grep -qx 'sigstore-namespace' <<<"${decl}" && grep -qx 'glidepath-control-plane' <<<"${decl}" \
    && ok "fresh-cluster judge: the dev render declares the root, sigstore-namespace and glidepath-control-plane" \
    || bad "fresh-cluster judge: the dev render's apps: $(tr '\n' ' ' <<<"${decl}")"
  man="$(python3 tests/fresh-cluster/apps.py manual "${LAB}/dev" | head -n 2 | tr '\n' ' ')"
  [ "${man}" = "crossplane external-secrets " ] && ok "fresh-cluster judge: manual syncs start with crossplane, then external-secrets" \
    || bad "fresh-cluster judge: manual sync order starts '${man}'"
  # I-8: the observability stack the test leaves out. The slim render is the dev profile with components.observability=false,
  # as run.sh makes it; apps.py leftout fails unless what it drops is exactly apps.LEFT_OUT, and the full render declares it.
  new "${TMP}/fresh-slim" dev fresh-dev kind --repo-url https://github.com/acme/gitops-cluster-fresh-dev --scm-owner acme \
    --tower-cluster fresh-dev --set components.observability=false
  render_ok "${TMP}/fresh-slim" "fresh-cluster slim (observability off)"
  new "${TMP}/fresh-full" dev fresh-dev kind --repo-url https://github.com/acme/gitops-cluster-fresh-dev --scm-owner acme \
    --tower-cluster fresh-dev
  render_ok "${TMP}/fresh-full" "fresh-cluster full dev"
  if lo="$(python3 tests/fresh-cluster/apps.py leftout "${TMP}/fresh-full" "${TMP}/fresh-slim")"; then
    ok "fresh-cluster: observability off drops exactly the LEFT_OUT apps ($(grep -c 'left out:' <<<"${lo}"))"
  else
    bad "fresh-cluster: leftout: ${lo}"
  fi
  # Not vacuous: comparing the full render with itself drops nothing, which leftout refuses.
  python3 tests/fresh-cluster/apps.py leftout "${TMP}/fresh-full" "${TMP}/fresh-full" >/dev/null \
    && bad "fresh-cluster: leftout accepted a render that drops nothing" || ok "fresh-cluster: leftout refuses a render that drops nothing"
else
  ok "fresh-cluster judge: skipped (no PyYAML)"
fi
for f in tests/fresh-cluster/run.sh tests/fresh-cluster/pull-image.sh tests/fresh-cluster/gate-routes.sh; do
  bash -n "${f}" && ok "bash -n ${f}" || bad "${f} does not parse"
done
