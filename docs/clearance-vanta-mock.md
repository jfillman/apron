# Clearance Vanta test double (`clearance.vantaMock`)

`clearance-vanta-mock` is a **test double of the Vanta API, not Vanta**. It lets the GRC push (`clearance-grc`, clearance
`docs/grc-push.md`, P-4) be proven live where there is no Vanta account: a change cleared in Clearance appears as an evidence
item, with a link back, in a service that answers like Vanta's custom-resource API. Owner decision, Strip Board A-46,
2026-11-28. It is off by default and refused on an upper-zone (prod) cluster.

With `clearance.vantaMock.enabled` this renders:

| Where | What |
|---|---|
| `55-clearance/vanta-mock/` (Application `vanta-mock`, namespace `vanta-mock`, pod security restricted) | the mock (one replica, in memory, https on 8443), its Service, a private CA and serving certificate (cert-manager), and a NetworkPolicy that denies everything but the `clearance-grc` pod |
| clearance Application (`55-clearance/clearance`) | the chart's `grc.*`: `baseUrl: https://vanta-mock.vanta-mock.svc:8443` (still https: nothing in the client is relaxed), `caSecret` (the private CA, for that one pod), `existingSecret: clearance-grc`, the ids, `envs`, `linkBase`; and `networkPolicy.grc`: no internet rule, one rule to the mock's pod |

## Keys

| Key | |
|---|---|
| `clearance.vantaMock.enabled` | default off |
| `clearance.vantaMock.clientId`, `evidenceResourceId`, `reportResourceId` | required; ids (letters, digits, `. _ -`) the mock accepts and `clearance-grc` sends. Not secrets |
| `clearance.vantaMock.envs` | required; the Clearance environments whose changes are pushed (the chart's `grc.envs`), e.g. `[dev]` |
| `clearance.vantaMock.linkBase` | optional; an https origin with no path. Default `https://clearance.<domain>` (the UI an item links back to: `<linkBase>/changes/<id>`) |
| `versions.clearance.grcImageDigest`, `vantaMockImageDigest` | required: the index digests of `clearance-grc` and `clearance-vanta-mock` from the release that first ships the double; `versions.clearance.chart` must be 0.59.0 or later |

`apron check` also needs `components.clearance` and `components.certManager`, and refuses `zone: upper`.

## The owner's step (Infisical)

One secret, in the cluster's Infisical project, **never in git and never hand-made in the cluster**:

- Key `clearance-vanta-mock-client-secret`: any long random value you choose. One ExternalSecret reads it into both
  `vanta-mock/vanta-mock-credentials` (the mock accepts it) and `<clearance namespace>/clearance-grc` (the push sends it), so the two
  cannot differ. Both use the key `client-secret` inside.

## The live check

Once synced (the release's digests pinned, the Infisical key present): see clearance `docs/grc-push.md`, "Testing against the mock",
and `cmd/clearance-vanta-mock/livecheck.sh` in the clearance repo. In short, restart `clearance-grc` (it pushes at start), port-forward
`svc/vanta-mock` and `GET /mock/resources?resourceId=<evidenceResourceId>`: each item's `externalUrl` is the Clearance change.

## Limits

- The state is in memory: a restart of the mock empties it; restart `clearance-grc` after it.
- It proves the push, the https rule, the link back and the full-replace behaviour. It does not prove a real Vanta accepts the same
  calls (that is clearance's sandbox runbook).
- Only the double is wired here. `clearance-grc` against the real Vanta (an Infisical secret per tenant, the real base URL) is a
  separate, later change to this repo.
