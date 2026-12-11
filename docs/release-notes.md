# Release notes: default changes

Apron has no tags; each entry is a change to what a render does when `cluster.yaml` says nothing. A key set in `cluster.yaml`
always wins over a default, and every default below has the value that restores the old behaviour.

## Clearance over https by default (SEC-3c, A-26)

The defaults live in one place, `clearance_https_defaults` in `hack/apronlib.py`, which `apron render` and `apron check` both
read (through `derive`). They apply only with `components.clearance` and `components.certManager` on (the prod and platform
profiles have `clearance: false`, so they are unchanged), and the https ones only when the cluster CA is on and every Clearance
chart the cluster runs has the https values (`versions.clearance.chart` 0.54.0+; the agent chart 0.54.0+ with the gate's agent;
the observe charts 0.66.0+ when they are on). Otherwise the cluster renders as before.

| Default now | Restore the old behaviour with |
|---|---|
| `components.trustManager: true`, `components.clusterCA: true` (with Clearance and cert-manager on) | `components.clusterCA: false`, then `components.trustManager: false` (this also keeps every https default below off) |
| `clearance.tls.enabled: true` (the core and API also serve https on 8443; 8080 stays, `clearance.tls.plainHttp` is still true) | `clearance.tls.enabled: false` |
| `clearance.gate.url: https://clearance-core.<namespace>.svc:8443` (plugin, wait Job and its admission pin, agent and audit-collector core URL, targets publisher and its egress) | `clearance.gate.url: http://clearance-core.<namespace>.svc:8080` |
| `clearance.gate.caConfigMap: hangar-cluster-ca` (when the gate or the targets publisher is on and a URL is in-cluster https) | `clearance.gate.url` on http (then `clearance.gate.caConfigMap: ""` if the plugin should not mount the CA) |
| `clearance.gate.waitCAConfigMap: hangar-cluster-ca` and `clearance.gate.waitCAInject: true` (with the gate; no unfinished wait Job may exist when it first rolls out) | `clearance.gate.waitCAInject: false`, `clearance.gate.waitCAConfigMap: ""` |
| `clearance.observe.caConfigMap: hangar-cluster-ca` (audit collector, when its core URL is in-cluster https) | `clearance.observe.coreURL` and `clearance.gate.url` on http (8080); then `clearance.observe.caConfigMap: ""` if the collector should not mount the CA |
| `clearance.observeAWS.apiURL: https://clearance-api.<namespace>.svc:8443` and `caConfigMap: hangar-cluster-ca` (AWS collector) | `clearance.observeAWS.apiURL` and `coreURL` on http (8080); then `clearance.observeAWS.caConfigMap: ""` if the collector should not mount the CA |

Not defaulted (still plain http on 8080 in a default render, a gap against the A-26 decision, raised as a `needs-architect` issue):
the Autopilot gateway and read API (`CLEARANCE_CORE_URL`, `CLEARANCE_API_URL`) and the Glidepath catalog's
`agentGates.clearanceUrl`. Neither product publishes a setting that trusts a private CA for its Clearance URL (the Autopilot
env contract has no such variable; the catalog chart has no CA value), and `SSL_CERT_FILE` is in neither. For Autopilot the keys
`autopilot.gateway.clearanceCoreURL`, `clearanceApiURL` and `clearanceCAConfigMap` exist as an explicit opt-in (https URLs, the
ConfigMap mounted with `SSL_CERT_FILE`, the Go gateway's egress on 8443); it is unverified against the gateway images.
`clearance.tls.plainHttp` stays true, so 8080 keeps answering.

`apron check` no longer demands `autopilot.gateway.go.plainHttp.clearanceApi` once `autopilot.gateway.clearanceApiURL` is https.

An explicit empty string (`caConfigMap: ""`) is a value and wins over a default; a key that is absent or null takes the default.
