# Trusting only your own core's key

Without this, the Clearance plugin believes whoever answers at `clearance.gate.url`. TLS protects that address, but the plugin does
not check who signed the answer. `clearance.gate.trustedKeyThumbprints` names the core's signing keys, and a change then counts as
cleared only with a token that one of them signed. What Clearance checks is in its
[trust model](https://github.com/jfillman/clearance/blob/main/docs/gate/trust-model.md#argo-cd-the-plugin-the-wait-job-and-the-agent).

A wrong list stops syncs of the gated apps, with a clear error (`CMP-REFUSED-TOKEN`). Running workloads are not touched.

## Turn it on

Do one cluster at a time, and let no release of a gated app run.

1. **Get the thumbprint** from the key's source, not from the core you are about to check: `clearance keys thumbprint --key-file FILE`.
   Then compare it with what the core says it signs with: `clearance keys thumbprint --url URL`.
2. **If the core is on another cluster**, sync the core's cluster first. Its gate host then serves `GET /v1/keys`, which the plugin
   and the wait Job read (rendered with `clearance.feedReaders`). Without it they refuse every change.
3. **The agent:** set `clearance.gate.trustedKeyThumbprints`, render, merge, sync. Then check
   that the grants (`kubectl get clearancegrants -A`) stay valid: with a wrong key the agent writes none and the old ones run out.
4. **The plugin:** set `clearance.gate.trustedKeysInject: true`, render, merge, sync. The repo-server restarts. Refresh one gated
   app: it must stay Synced. `clearance-cmp doctor` in the sidecar says whether the core's key is trusted.

## Replace the core's key

The order matters. A core that signs with a key the clusters do not list stops every gated app.

1. Add the new thumbprint beside the old one, on every cluster with a gate, and sync.
2. Replace the key on the core.
3. The core signs its live tokens again with the new key when it starts. Remove the old thumbprint once every gated app has synced
   and no change cleared before the switch still waits to be applied.

## Turn it off

Set `trustedKeysInject: false` and sync, then remove `trustedKeyThumbprints` in a later render.
