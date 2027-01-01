# cert-manager

Apron installs cert-manager with `components.certManager: true` (on in every profile): jetstack's chart, pinned in
`templates/10-crds-operators/cert-manager/application.yaml`, with its CRDs. Settings for it live under `certManager:` in
`cluster.yaml`; there is one today. What tenant namespaces may request is set under `admission:`
([below](#tenant-certificate-names-admissioncertificatenames)).

## DNS-01 self-check resolvers (`certManager.dns01RecursiveNameservers`)

Before cert-manager tells the ACME server a DNS-01 challenge is ready, it checks that the `_acme-challenge` TXT record
has propagated. To do that it finds the zone's authoritative nameservers (an SOA lookup) and asks them. By default
those lookups go through the controller pod's `/etc/resolv.conf`, which on Kubernetes is the cluster DNS (CoreDNS)
and whatever it forwards to.

That fails when the cluster's DNS cannot answer for the public zone:

- **split-horizon DNS**: the cluster's resolver has a private view of the zone (or of a parent zone), so the SOA or
  TXT answer is not the public one and the check never passes;
- **unreliable in-cluster DNS**: the upstream that CoreDNS forwards to times out or returns SERVFAIL for the SOA query,
  so the challenge sits with `Could not determine the zone ... SERVFAIL` while the TXT record is already public.

cert-manager's answer for both ([Setting nameservers for DNS01 self check](https://cert-manager.io/docs/configuration/acme/dns01/#setting-nameservers-for-dns01-self-check))
is to name the recursive resolvers it should use. Apron's knob:

```yaml
certManager:
  dns01RecursiveNameservers: ["1.1.1.1:53", "8.8.8.8:53"]
```

| Key | Default | Meaning |
|---|---|---|
| `certManager.dns01RecursiveNameservers` | unset (off) | a list of `host:port` recursive resolvers. Set, the controller runs with `--dns01-recursive-nameservers=<the list, comma-joined>` and `--dns01-recursive-nameservers-only` (the chart's `dns01RecursiveNameservers` and `dns01RecursiveNameserversOnly`), so every DNS-01 self-check lookup goes to these resolvers and none to the pod's `resolv.conf`. Unset or empty, nothing is rendered and cert-manager uses `resolv.conf` as before |

`apron check` refuses the key unless it is a list, refuses any entry that is not `host:port` (an IPv4 address, a DNS
name or a bracketed IPv6 address such as `[2606:4700:4700::1111]:53`, and a port 1-65535), refuses a resolver listed
twice, and refuses a non-empty list without `components.certManager`. Plain DNS only: cert-manager also takes
DNS-over-HTTPS URLs here, which Apron does not accept today.

It changes the DNS lookups cert-manager's controller makes for DNS-01 challenges: finding the challenge's zone, following
CNAMEs and the propagation self-check. It does not change how pods resolve names, what CoreDNS forwards to, or how the ACME
server validates the challenge (it always uses public DNS).

### Security note

With the key set, cert-manager sends its DNS-01 propagation queries (the SOA and TXT lookups for each challenged name,
such as `_acme-challenge.<host>`) to the resolvers you list, not to the cluster's DNS. Those resolvers, and the network
path to them, see which names this cluster is getting certificates for and when. Choose resolvers you trust with that
(a public resolver whose privacy policy you accept, or your own recursive resolver), and make sure the controller pod's
egress allows them on the port you give. A resolver that lies can only delay or pass the self-check early; it cannot
issue a certificate, since the ACME server validates the challenge itself. The names are public once the certificate
is in the Certificate Transparency logs anyway, but the timing and the resolver's view of them are not.

Because `--dns01-recursive-nameservers-only` is set, cert-manager does not fall back to the cluster's DNS, and the listed
resolvers are not interchangeable for the final check:

- finding the challenge's zone (an SOA lookup when the challenge is prepared) and following CNAMEs try the resolvers in
  order and use the first that answers;
- the self-check skips its authoritative-nameserver step in this mode (the zone and NS lookup whose failure reads
  `Could not determine the zone ...` in the default mode) and asks **every** listed resolver for the TXT
  record. It passes only when each one answers and returns the expected value. One unreachable resolver keeps the challenge
  waiting even if the others answer, so a second resolver adds coverage, not failover. List only resolvers the controller
  can always reach.

The self-check can also take longer, since a recursive resolver may cache a negative or old answer until its TTL runs out.

## Tenant certificate names (`admission.certificateNames`)

ClusterIssuer `hangar-cluster-ca` signs for every namespace. `30-policy/cert-names` limits what a tenant namespace, one named
`app-*` or `infra-*`, may ask for. Platform namespaces are not judged. Rendered with `components.policy` and `components.certManager`.

| `admission.certificateNames` | Effect |
|---|---|
| `warn` (default) | admitted; the requester gets a warning and the API server's audit log an entry |
| `deny` | refused |
| `off` | no policy is rendered |

In a tenant namespace:

- **Certificate**: `dnsNames` and `commonName` are names in that namespace: `<service>.<namespace>`, also with `.svc` or
  `.svc.cluster.local`, a pod name in front of the Service, or `*` as the first label. The tenant's own app name (the namespace's
  `hangar.io/app` label) is also accepted as a bare name. No `isCA`, `ipAddresses`, `uris`, `emailAddresses`, `otherNames` or
  `literalSubject`. `usages` must be set and include `server auth`; the others allowed are `digital signature`,
  `key encipherment` and `key agreement`.
- **CertificateRequest**, and ACME **Order** and **Challenge**: created by cert-manager only. They carry an encoded signing
  request that an admission policy cannot read; cert-manager builds it from a Certificate that was judged.
- **Issuer**: no `spec.ca`.
- **Ingress and Gateway annotations**: cert-manager turns them into a Certificate in the same namespace, and that Certificate is
  judged. In `deny` the Ingress is admitted and the refusal shows in cert-manager's log, not to whoever applied the Ingress. Set
  `cert-manager.io/usages: "digital signature,key encipherment,server auth"` on it.
- **CertificateSigningRequest** (`certificates.k8s.io`): a tenant ServiceAccount may not address one to a cert-manager issuer.

The policy does not check that the named Service exists. Public host names are refused in every tenant namespace: Apron has no
rule yet that says which host belongs to which tenant. An update that does not change `spec` is not judged, and a Certificate
that already exists keeps renewing, so look at the existing ones before you set `deny`:

```
kubectl get certificates -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,CN:.spec.commonName,DNS:.spec.dnsNames,USAGES:.spec.usages' | grep -E '^(NS|app-|infra-)'
```
