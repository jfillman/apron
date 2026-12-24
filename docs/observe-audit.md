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
that gap. It lists the namespaces labelled `clearance.hangar.io/protected=true` (Clearance 0.75.0 labels them with that key
on every install; accepting the permanent-domain key too is left to the CLR-1 change), reads the installed policy (the
`kube-system/audit-policy` ConfigMap that `install` mirrors), and fails naming every protected namespace the policy does
not cover. It changes nothing.

Covered means, for each of the five write verbs the collector reads (`create`, `update`, `patch`, `delete`,
`deletecollection`): the first rule that matches the verb and the namespace records `RequestResponse`, and neither that
rule's `omitStages` nor the policy's omits `ResponseComplete`, the only stage the collector reads. Rules that name
resources, users, groups or URLs are exceptions (Secrets, status writes, control-plane loops) and are skipped. A kubectl
error (unreachable context, forbidden read) fails the check with kubectl's message; only a ConfigMap that does not exist
means "no installed policy".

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
- `install` restarts the API server when any audit file it installs differs from the one on the node (see Rotating below), and
  does nothing when none does.
- `verify` fails when the collector's log shows TLS handshake failures (`bad certificate`, `unknown certificate authority`) in
  the last ten minutes, and says how many.
- `prepare` refuses a directory that already holds keys, so a rotation is always a new directory.

## Rotating the certificates

`prepare` into a new directory makes new CAs and certificates. Then `secret` with the new directory, restart the collector,
`install --dry-run`, `install`, `verify`.

The API server reads the audit policy and the webhook kubeconfig (and the client certificate and CA it names) only when it
starts. A rotation changes those files and leaves the flags alone, so the manifest looked unchanged. Older versions of this
script then printed "manifest already carries the flags", left the API server running on the old client certificate, and
the collector logged `http: TLS handshake error ... remote error: tls: bad certificate` every second or two while no audit
batch got through. `verify` did not see it.

Now `install` compares each file with the node's copy before overwriting it. If any differ (policy, kubeconfig, CA, client
certificate or key), it stamps a hash of the files into the manifest as the annotation `hangar.io/audit-files`, so the
manifest really changes, and swaps it in with the same backup, one-rename swap, readiness wait and rollback as the first
install. Before it overwrites anything it copies the node's audit files to `/etc/kubernetes/hangar-backup/audit.<time>`; if the
mTLS probe fails, the API server does not come back, or the run is interrupted before the swap, it puts them back so a retry still
sees them as changed. It waits for the running API server pod to carry the new hash, not just the flags. The `--max-load` guard runs
before any of this. When no file differs, nothing restarts. `--dry-run` prints either "the API server will restart: <why>"
or "nothing to restart". The next `verify` fails while the old handshake errors are still inside its ten-minute window; wait
them out and run it again.

### Recovering with an older script

If `install` printed "manifest already carries the flags" after a rotation and the collector logs `bad certificate`, the API
server is still on the old files (which are already correct on the node). Make the kubelet restart it by stopping its
container on the control-plane node; the kubelet starts it again from the same manifest:

    crictl ps --name kube-apiserver -q | xargs crictl stop

then `kubectl get --raw /readyz` until it answers, and `verify`. This is a short API outage; do it when `--max-load`
would have allowed it.

## After a cluster is recreated

The node files and flags are gone. Run `install` again with the same directory.
