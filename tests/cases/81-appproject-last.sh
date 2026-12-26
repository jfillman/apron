# tests/cases/81-appproject-last.sh (see tests/run.sh)
# group: render
# secs: 2
# needs: lab
echo "== 81. an app's AppProject is deleted after its Applications (OFF-1: resources finalizer on the AppProject)"
# The rendered chart file is a Helm template, so these are text checks on its metadata block (the lines before `spec:`).
for C81 in dev prod; do
  P81="${LAB}/${C81}/02-argocd-apps/tenant-appprojects/chart/templates/appproject.yaml"
  M81="$(sed -n '/^metadata:$/,/^spec:$/p' "${P81}" | grep -v '^ *#')"
  if grep -A1 '^  finalizers:$' <<<"${M81}" | grep -qx '    - resources-finalizer.argocd.argoproj.io'; then
    ok "${C81}: the app's AppProject carries the resources finalizer"
  else
    bad "${C81}: the app's AppProject has no resources finalizer (${P81})"
  fi
  # The Application that renders the AppProject waits for it to go: it must not be in that project itself, or neither could.
  A81="${LAB}/${C81}/02-argocd-apps/tenant-appprojects/applicationset.yaml"
  has "${A81}" '^      project: default$' "${C81}: <app>-onboarding runs in the default project, not the one it deletes"
  has "${A81}" '^        - resources-finalizer\.argocd\.argoproj\.io$' "${C81}: <app>-onboarding cascades to the AppProject"
done
