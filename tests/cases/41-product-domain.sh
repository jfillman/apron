# tests/cases/41-product-domain.sh (see tests/run.sh)
# group: render
# secs: 6
# clearance N-7: clearance.productDomain and clearance.gate.domainStep reach the core's and the agent's charts and the
# plugin sidecar; unset, nothing renders (the lab renders above are byte for byte the same).
i44 gate-n7 --set clearance.productDomain=clearance.example --set clearance.gate.domainStep=2
render_ok "${TMP}/gate-n7" "a product domain at step 2"
has "${TMP}/gate-n7/56-clearance-gate/agent/application.yaml" '^        productDomain: "clearance.example"$' "the agent's productDomain"
has "${TMP}/gate-n7/56-clearance-gate/agent/application.yaml" '^          step: 2$' "the agent's domainMigration.step"
has "${TMP}/gate-n7/01-argocd-platform/argocd-apps-install/application.yaml" '^                - \{name: CLEARANCE_PRODUCT_DOMAIN, value: "clearance.example"\}$' "the plugin sidecar's CLEARANCE_PRODUCT_DOMAIN"
has "${TMP}/gate-n7/01-argocd-platform/argocd-apps-install/application.yaml" '^                - \{name: CLEARANCE_DOMAIN_STEP, value: "2"\}$' "the plugin sidecar's CLEARANCE_DOMAIN_STEP"
rule gate-n7-dev --set clearance.productDomain=clearance.example
render_ok "${TMP}/gate-n7-dev" "a product domain on the dev cluster (the core's)"
has "${TMP}/gate-n7-dev/55-clearance/clearance/application.yaml" '^        productDomain: "clearance.example"$' "the core's productDomain"
i44 gate-n7-default --set clearance.productDomain=clearance.example
render_ok "${TMP}/gate-n7-default" "a product domain, no step"
has "${TMP}/gate-n7-default/56-clearance-gate/agent/application.yaml" '^          step: 1$' "the step defaults to 1"
i44 gate-n7-off
render_ok "${TMP}/gate-n7-off" "no product domain"
if grep -rq 'productDomain\|CLEARANCE_PRODUCT_DOMAIN\|domainMigration' "${TMP}/gate-n7-off"; then bad "no domain: a product-domain value rendered"; else ok "no domain: nothing renders"; fi
i44 gate-n7-bad --set clearance.productDomain=Clearance.Example
i44_refused gate-n7-bad "clearance.productDomain is 'Clearance.Example'" "a product domain that is not a lower-case DNS name"
i44 gate-n7-step --set clearance.productDomain=clearance.example --set clearance.gate.domainStep=4
i44_refused gate-n7-step "clearance.gate.domainStep is 4" "a migration step other than 1, 2 or 3"
i44 gate-n7-nodomain --set clearance.gate.domainStep=2
i44_refused gate-n7-nodomain "clearance.gate.domainStep needs clearance.productDomain" "a step with no domain"
i44 gate-n7-label --set clearance.productDomain=$(printf 'a%.0s' $(seq 64)).example
i44_refused gate-n7-label "each at most 63 characters" "a product domain with a label over 63 characters"
i44 gate-n7-float --set clearance.productDomain=clearance.example --set clearance.gate.domainStep=2.0
i44_refused gate-n7-float "clearance.gate.domainStep is " "a fractional migration step"
