# tests/cases/41-product-domain.sh (see tests/run.sh)
# group: render
# secs: 6
# clearance N-7 (W-39): clearance.productDomain reaches the core's, the agent's and the audit collector's charts and the plugin
# sidecar's CLEARANCE_PRODUCT_DOMAIN, and nothing passes a migration step. Clearance 0.75.0 renders nothing without a domain, so
# apron check refuses it unset wherever Clearance runs (the profiles carry the legacy domain).
i44 gate-n7 --set clearance.productDomain=clearance.example
render_ok "${TMP}/gate-n7" "a product domain"
has "${TMP}/gate-n7/56-clearance-gate/agent/application.yaml" '^        productDomain: "clearance.example"$' "the agent's productDomain"
has "${TMP}/gate-n7/01-argocd-platform/argocd-apps-install/application.yaml" '^                - \{name: CLEARANCE_PRODUCT_DOMAIN, value: "clearance.example"\}$' "the plugin sidecar's CLEARANCE_PRODUCT_DOMAIN"
rule gate-n7-dev --set clearance.productDomain=clearance.example
render_ok "${TMP}/gate-n7-dev" "a product domain on the dev cluster (the core's)"
has "${TMP}/gate-n7-dev/55-clearance/clearance/application.yaml" '^        productDomain: "clearance.example"$' "the core's productDomain"
new "${TMP}/gate-n7-obs" prod hangar-prod kind --repo-url https://github.com/acme/gitops-cluster-hangar-prod --scm-owner acme --fleet-hub hangar-dev --fleet-repo-url https://github.com/acme/gitops-cluster-hangar-dev "${OBS_SET[@]}" \
  --set clearance.productDomain=clearance.example
render_ok "${TMP}/gate-n7-obs" "a product domain on the audit collector"
has "${TMP}/gate-n7-obs/57-clearance-observe/application.yaml" '^        productDomain: "clearance.example"$' "the collector's productDomain"
if grep -rq 'domainMigration\|CLEARANCE_DOMAIN_STEP' "${TMP}/gate-n7" "${TMP}/gate-n7-dev" "${TMP}/gate-n7-obs"; then bad "a migration step rendered"; else ok "no migration step is passed anywhere"; fi
i44 gate-n7-bad --set clearance.productDomain=Clearance.Example
i44_refused gate-n7-bad "clearance.productDomain is 'Clearance.Example'" "a product domain that is not a lower-case DNS name"
i44 gate-n7-label --set clearance.productDomain=$(printf 'a%.0s' $(seq 64)).example
i44_refused gate-n7-label "each at most 63 characters" "a product domain with a label over 63 characters"
# Unset where Clearance runs: refused by check (and so by render), for the core, the gate and the collector.
i44 gate-n7-none --set clearance.productDomain=
i44_refused gate-n7-none "clearance.productDomain is not set" "the gate with no product domain"
rule gate-n7-none-dev --set clearance.productDomain=
rule_refused gate-n7-none-dev "clearance.productDomain is not set" "the core with no product domain"
