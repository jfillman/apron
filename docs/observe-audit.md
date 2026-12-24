# API server audit webhook

`hack/observe-audit.sh` turns on the kube-apiserver audit webhook that feeds Clearance's Kubernetes audit collector. The
flags and files live on the control-plane node, so an Argo CD Application can't set them. Clearance's
`docs/observe-k8s-runbook.md` explains what each piece is for.

## Order

1. `prepare` makes the keys and certificates on your machine and renders the audit policy from the Clearance release tag.
2. `secret` creates the collector's TLS Secret.
3. Deploy the collector with `webhook.service.clusterIP` set to the same IP `prepare` was given.
4. `install --dry-run` shows the manifest change. `install` makes it.
5. `verify`, then check `GET /v1/coverage?scope=<cluster>` on the Clearance core.
6. `check --context CTX` (read-only, any time).

## `check`: does the policy cover every protected namespace?

`prepare` renders the policy for the namespaces you give it, so a namespace labelled protected afterwards, or left out of
`--namespaces`, is silently recorded at `Metadata` only: Clearance sees that something changed, not what. `check` closes
that gap. It lists the namespaces labelled `protected=true` under either Clearance key prefix (the legacy
`clearance.hangar.io/protected` and the permanent `clearancehq.dev/protected`; see Clearance's `docs/product-domain.md`),
reads the installed policy (the `kube-system/audit-policy` ConfigMap that `install` mirrors), and fails naming every
protected namespace that no `RequestResponse` write rule names. It changes nothing.

    hack/observe-audit.sh check --context CTX                           # the installed policy
    hack/observe-audit.sh check --context CTX --policy DIR/audit-policy.yaml   # a render, before install

Run the second form after `prepare` and before `install`: it is the only way to catch a missing namespace before the API
server restarts. `check` reads the ConfigMap, not the node's file; the two are written by the same `install`, so they
agree unless someone edited one by hand. A cluster with no protected namespace and no installed policy passes.

## Guardrails

- `install` stops unless the node reached by `--node-exec` is the control plane of `--context`.
- It stops if the node's load is over `--max-load`, or the collector is not ready at the IP in its certificate.
- It proves mutual TLS from the node with the real client certificate before it changes the manifest.
- It backs up the manifest, swaps it in one rename, and restores it if the API server doesn't return with the flags.
- `prepare` refuses a directory that already holds keys, so a rotation is always a new directory.

## After a cluster is recreated

The node files and flags are gone. Run `install` again with the same directory.
