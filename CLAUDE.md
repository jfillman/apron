# apron

Apron deploys Hangar onto a Kubernetes cluster: it renders the cluster's own GitOps repo from a small
`cluster.yaml` (token templates, an interim engine), then onboards the cluster with two Argo CD instances and
the root app-of-apps. It is the install path for every other Hangar product.

Hangar is an internal developer platform: a Crossplane control plane, Argo CD/GitOps delivery, a Backstage portal
(the Tower plugin plus the backstage app), the Glidepath CI/CD engine, Apron (installs it onto clusters), Airframe
(XRDs, compositions and the app chart) and Autopilot (bounded AI agent workloads).

## Layout

- `apron` the CLI entry point (bash: `init`, `render`, `up`, `fleet`, `identity`, `verify`, `resume`, `down`; see `docs/cli.md`).
- `hack/` the Python behind it: `render.py` (renderer), `check.py` (invariants), `new_cluster.py`, `apronlib.py`.
- `profiles/` what a cluster runs (`dev`, `prod`, `platform`); `runtimes/` where (`existing`, `kiac`, `kind`, `eks`).
- `templates/` the numbered token templates that become the cluster repo; `templates/TOKENS.md` lists every token and
  `templates/cluster-defaults.yaml` the defaults.
- `versions.yaml` the one place Apron pins Airframe, Glidepath, Clearance images and the Argo CD chart.
- `tests/` offline tests (`tests/cases/*.sh`, `tests/policy/`, `tests/cli/`, `tests/fresh-cluster/`).
- `docs/` user and operator docs (mkdocs).

## Build, test, lint

- There is no build step and no linter. Everything is tested by `bash tests/run.sh` (offline, no cluster); useful
  forms: `-j 1`, a case name (`bash tests/run.sh gate-rule`), `--group render --shard 2/4`, `--list` (shows each
  case's group, rough duration and needs). The policy and admission groups need envtest binaries
  (`KUBEBUILDER_ASSETS`); CI sets `APRON_REQUIRE_ENVTEST=1` so a skipped suite fails.
- CI (`.github/workflows/test.yaml`, every pull request and push to main) runs seven shards of that runner, then one
  `run` job that passes only when all passed. `install-checks.yaml` (multi-arch image pins, the CLI under bash 3.2;
  also nightly) and `fresh-cluster.yaml` (an empty kind cluster gets the dev profile; GitHub Actions only, never run
  it on a laptop) run on changes to what renders a cluster. `clearance-start.yaml` starts the pinned Clearance core with our
  policy bundle and loads the observer rules (GitHub Actions only) when the pins, the bundle or the rules change.

## Releases and versioning

Apron itself has no tags or release workflow. What it installs is pinned in `versions.yaml`: cut the tag in the
product's repo, then bump the pin here and `apron render` every cluster repo (the file's header says so).

## Rules

- Work from an approved spec (its status line says `approved` and gives the date). If your task does not trace to
  one, or the spec does not answer a question you need answered, stop and ask: open an issue in this repository
  labelled `needs-architect` with the question, what you checked and what you would do if you had to choose.
  Decisions that belong to the owner are labelled `needs-james`.
- One task, one pull request. Branch from `main`, never push to `main`, do not merge your own pull request. Follow
  CONTRIBUTING.md, including the sign-off where it asks for it (`git commit -s`).
- No hardcoded cluster names or GitHub owners in code or config: they are configuration.
- Clearance is a separate product. Use it only through its published images, charts, APIs and clients, at a pinned
  version. Never vendor its code or rely on an unpublished detail. Needing a change there goes to the architect.
- Say what is true: done means demonstrated by the acceptance criteria. Name checks you skipped or that fail, and
  separate what you verified from what you assume.
- This repository is public: no account ids, bucket names, real identifiers or business reasoning in files, commit
  messages, pull request text or issues.

## Gotchas

- The full test suite takes about five minutes; run the case you changed first, the whole suite once before the PR.
- The renderer must leave no `@@` token, no old cluster name and no hardcoded owner: `tests/cases/` render the lab
  pair, the cross pair and an existing cluster with another owner to prove it. A new token goes in `TOKENS.md`.
- Rendering is Apron's own token templates and is expected to be replaced by the kubara catalog; do not build on
  the template format (README).
- Image pins in `versions.yaml` are digests and must list both linux/amd64 and linux/arm64 (`hack/check_multiarch.py`).
- The shell entry points must run under macOS bash 3.2 with `set -u`.
