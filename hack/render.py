#!/usr/bin/env python3
"""apron render: turn a cluster.yaml into the cluster's GitOps repo contents.

    python3 hack/render.py --cluster DIR/cluster.yaml --out DIR [--apron-root PATH] [--check]
    python3 hack/render.py --cluster DIR/cluster.yaml --print-values

Reads cluster.yaml, layers it over profiles/<profile>.yaml, runtimes/<runtime>.yaml and versions.yaml (cluster.yaml
wins), derives everything that follows from the cluster's name, then copies the selected templates/ paths
(templates/MANIFEST) into DIR, switching `#@if`/`#@end` lines and substituting @@TOKEN@@s strictly: an unknown token
or a leftover `@@` is an error naming file:line. Deterministic and re-runnable: files it rendered before and no longer
renders are removed (tracked in DIR/.apron-rendered); DIR/cluster.yaml and DIR/.git are never touched.
"""
import argparse
import fnmatch
import ipaddress
import json
import os
import re
import sys
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from tower_reads import catalog_rules  # noqa: E402
from apronlib import (AUTOPILOT_GATEWAY_PRINCIPAL, argocd_exclude_runs_problems, argocd_webhook_problems, client_setting_problem, FOREIGN_CLUSTERS_MIN_CHART, LAB_ONLY_KEYS, ROOT, ApronError, product_domain_problems, clearance_slack_problems, clearance_slack_url, clearance_vanta_mock_problems, evaluate, gate_agent_ceiling,  # noqa: E402
                      gate_migration_window, gate_rule, get, jwks_url, lab_networking, parse_vkey, resolve, tenant_sync_paused, trusted_ca_problems)

TOKEN = re.compile(r"@@([A-Z0-9_]+)@@")
STATE = ".apron-rendered"
# signing-pki/ holds the cluster's public certificates (docs/signing-pki.md): committed by hand, never rendered over.
KEEP = {"cluster.yaml", ".git", STATE, "clusters.yaml", "signing-pki"}
NEVER_RENDER = {"MANIFEST", "TOKENS.md"}
# Tokens that may legitimately render empty (an optional value the chart treats as "not set").
MAY_BE_EMPTY = {"AUTOPILOT_CLEARANCE_CA_CONFIGMAP", "GLIDEPATH_CLEARANCE_CA_CONFIGMAP", "CI_ZONE", "CLEARANCE_LEDGER_TOWER_HOSTNAMES_MORE", "CLEARANCE_GITHUB_APP_ID", "CLEARANCE_GATE_HOST_ALIAS", "GLIDEPATH_PROMOTER_REPO", "FLIGHT_PREFIX", "FLIGHT_PROMOTER_SUBJECT_RE", "TOWER_HOST_ALIAS_IP", "TOWER_BASE_URL", "ITSM_PROVIDER", "ITSM_WEBHOOK_URL", "CLEARANCE_GATE_WAIT_IMAGE", "CLEARANCE_LEDGER_HOST_ALIASES_MORE", "AUTOPILOT_GO_IMAGE", "AUTOPILOT_GO_BROKER_URL", "AUTOPILOT_GO_GITHUB_OWNERS", "AUTOPILOT_GO_AIRFRAME_OWNER", "AUTOPILOT_GO_UPPER_CLUSTERS", "AUTOPILOT_GO_XR_NAMESPACES", "AUTOPILOT_GO_XR_NAMES", "AUTOPILOT_GO_DELEGATES", "AUTOPILOT_GO_SERVE_DELEGATES", "AUTOPILOT_GO_NOTIFIERS", "AUTOPILOT_GO_AUDITORS"}


def signing_file(v, name):
    """A public file from the cluster repo's signing-pki/ directory (render() sets v["_dir"]), as a JSON string: valid
    YAML double-quoted, so a PEM bundle or a JSON document goes into a values file on one line. "" without a directory
    (a test that only lists the tokens); a missing or empty file is an error, because the flag that reads it is on."""
    d = v.get("_dir")
    if not d:
        return ""
    path = os.path.join(d, "signing-pki", name)
    try:
        with open(path) as fh:
            text = fh.read()
    except OSError:
        raise ApronError(f"signing-pki/{name} is missing in {d}: build it with hack/build-trust-root.sh (docs/signing-pki.md)")
    if not text.strip():
        raise ApronError(f"signing-pki/{name} is empty")
    return json.dumps(text)


def signing_dir_check(out_dir):
    """Every file in signing-pki/ must be public: refuse a private key in any of them, not only the two a template reads."""
    d = os.path.join(out_dir, "signing-pki")
    if not os.path.isdir(d):
        return
    for f in sorted(os.listdir(d)):
        path = os.path.join(d, f)
        if os.path.isfile(path):
            with open(path, errors="replace") as fh:
                if "PRIVATE KEY" in fh.read():
                    raise ApronError(f"signing-pki/{f} holds a private key: only public certificates and keys belong here")


def allowed_chart_repos(g):
    """cluster.yaml `allowedChartRepos`: operator-approved chart repository URLs a tenant's deploy.chart may name."""
    raw = g("allowedChartRepos", None)
    if raw is None:
        return []
    if not isinstance(raw, list) or not all(isinstance(r, str) for r in raw):
        raise ApronError("allowedChartRepos must be a list of repository URL strings")
    out = list(raw)
    for r in out:
        if not re.fullmatch(r"(https|http|ssh|git|oci)://[^\s,'\"\\?#]+", r):
            raise ApronError(f"allowedChartRepos: {r!r} is a repository URL (https://host/path), with no space, comma or quote")
        if not urllib.parse.urlparse(r).hostname:
            raise ApronError(f"allowedChartRepos: {r!r} has no host name (https://host/path)")
    return out


def gate_ledger_writer(g):
    """cluster.yaml promotion.gateLedger.writer: "" when unset, else direct or api (glidepath docs/admin/api.md, Gate verdicts)."""
    w = g("promotion.gateLedger.writer", None)
    if w in (None, ""):
        return ""
    if w not in ("direct", "api"):
        raise ApronError(f"promotion.gateLedger.writer is {w!r}: direct (the catalog's default) or api")
    return w


# The first glidepath release whose glidepath-control-plane has registryCredentials.pullKey (glidepath#408). None: only `main` has it.
GLIDEPATH_REGISTRY_PULL_KEY_MIN = None
REGISTRY_PUSH_KEY = "registry-credentials-dockerconfigjson"


def registry_pull_key(g):
    """cluster.yaml registries.pullCredentialKey: "" when unset, else the platform secret store's key of a registry credential that can
    only pull. Glidepath then gives it to every managed namespace but the pipeline namespaces. Refused with a Glidepath that does not
    know the value: its chart would ignore it, and apps would silently keep the credential that can push."""
    k = g("registries.pullCredentialKey", None)
    if k in (None, ""):
        return ""
    if not isinstance(k, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", k):
        raise ApronError(f"registries.pullCredentialKey is {k!r}: the name of a secret (letters, digits, '.', '_', '-')")
    if k == REGISTRY_PUSH_KEY:
        raise ApronError(f"registries.pullCredentialKey cannot be {REGISTRY_PUSH_KEY}: that is the credential that can push")
    ref = str(g("versions.glidepath", "") or "")
    m = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)", ref)
    if ref != "main" and not (GLIDEPATH_REGISTRY_PULL_KEY_MIN and m and tuple(map(int, m.groups())) >= GLIDEPATH_REGISTRY_PULL_KEY_MIN):
        raise ApronError(f"registries.pullCredentialKey needs a Glidepath that has registryCredentials.pullKey; versions.glidepath is {ref or 'unset'} (main has it)")
    return k


def gate_reports_transport(g):
    """cluster.yaml glidepath.gateReports.transport: "" when unset, else configmap or log (glidepath catalog gateReports.transport,
    pipeline trust T4, W-8: how api-compat-gate and policy-validation-gate hand their report to comment-pr-check-result)."""
    t = g("glidepath.gateReports.transport", None)
    if t in (None, ""):
        return ""
    if t not in ("configmap", "log"):
        raise ApronError(f"glidepath.gateReports.transport is {t!r}: configmap (the catalog's default) or log")
    return t


def tokens(v):
    """Every @@TOKEN@@ and where its value comes from (templates/TOKENS.md documents the same list)."""
    lab = lab_networking(v)
    # Lab-only keys read as unset off a lab runtime (docs/lab-networking.md): no hostAlias or lab address is ever rendered.
    g = lambda k, d=None: (d if (k in LAB_ONLY_KEYS and not lab) else get(v, k, d))  # noqa: E731
    scm_host = g("scm.host")
    # argocd.excludePipelineRuns has no token: the two argocd-cm templates read it in `#@if`.
    for problem in argocd_exclude_runs_problems(v):
        raise ApronError(problem)
    t = {
        "CLUSTER_NAME": v["name"],
        "CLUSTER_DOMAIN": v["domain"],
        "ISSUER": v["issuer"],
        "REPO_URL": v["repoURL"],
        "TENANTS_REPO_URL": v["tenantsRepoURL"],
        "TENANTS_REPO_NAME": v["tenantsRepoName"],
        # glidepath#321: the control plane's policyValidation.clusters, one {tenantsRepoURL} per other cluster in the fleet's
        # clusters.yaml (apronlib.fleet_tenants_repos), as a JSON flow map. Used only under `#@if fleetTenantsRepos`.
        "GLIDEPATH_POLICY_VALIDATION_CLUSTERS": json.dumps(v.get("fleetTenantsRepos") or {}),
        "FLEET_REPO_URL": g("fleet.repoURL") or v["repoURL"],
        "SCM_HOST": scm_host,
        "SCM_HOST_RE": re.escape(scm_host or ""),
        "SCM_OWNER": g("scm.owner"),
        "REGISTRY_HOST": g("registry.host"),
        # The chart repositories a tenant AppProject allows (sourceRepos) besides Airframe's: `allowedChartRepos` in
        # cluster.yaml. The AppProjects and the Clearance plugin's allow list read this one list, so they cannot differ.
        "ALLOWED_CHART_REPOS_LIST": json.dumps(allowed_chart_repos(g)),
        "CLEARANCE_GATE_CHART_REPOS": ",".join([f"https://{scm_host}/{g('scm.owner')}/airframe.git"] + allowed_chart_repos(g)),
        "REGISTRY_OWNER": g("registry.owner"),
        "GATEWAY_NAMESPACE": g("gateway.namespace", "hangar-gateway"),
        "GATEWAY_NAME": g("gateway.name", "hangar"),
        # How browsers and other clusters reach this gateway's hostnames: https where TLS ends at a cloud load balancer
        # (runtime eks), http on the lab's NodePorts.
        "GATEWAY_SCHEME": g("gateway.scheme", "") or "http",
        "TRAEFIK_SERVICE_TYPE": g("traefik.serviceType"),
        "TRAEFIK_HTTP_NODEPORT": g("traefik.httpNodePort", ""),
        "TRAEFIK_HTTPS_NODEPORT": g("traefik.httpsNodePort", ""),
        "INFISICAL_URL": g("infisical.url", ""),
        "INFISICAL_NODEPORT": g("infisical.nodePort"),
        "INFISICAL_BOOTSTRAP_IMAGE_TAG": g("infisical.bootstrapImageTag"),
        "INFISICAL_PG_PASSWORD": g("generated.infisicalPgPassword", ""),
        "INFISICAL_REDIS_PASSWORD": g("generated.infisicalRedisPassword", ""),
        "REKOR_MYSQL_PASSWORD": g("generated.rekorMysqlPassword", ""),
        "REKOR_MYSQL_ROOT_PASSWORD": g("generated.rekorMysqlRootPassword", ""),
        "HUB_NAME": g("fleet.hub", ""),
        "HUB_DOMAIN": g("fleet.hubDomain", ""),
        "HUB_ADDRESS": g("fleet.hubAddress", ""),
        # The hub's API server, as this cluster reaches it (fleet.hubApiServer), its host for hostAliases, and its CA
        # (fleet.hubCaData, base64 PEM - public): where observability.remoteWrite sends trace metrics.
        "HUB_API_SERVER": g("fleet.hubApiServer", ""),
        "HUB_API_HOST": (g("fleet.hubApiServer", "") or "").split("://")[-1].split("/")[0].rsplit(":", 1)[0],
        "HUB_CA_DATA": g("fleet.hubCaData", ""),
        "RELAY_URL": g("fleet.relayUrl") or (f"http://{g('fleet.hubAddress') or g('fleet.hubDomain')}:30880"
                                             if (g("fleet.hubAddress") or g("fleet.hubDomain")) else ""),
        "TOWER_CLUSTER": g("tower.cluster", ""),
        "TOWER_ISSUER": g("tower.issuer", ""),
        # The audience of every token Tower (and its cluster's Prometheus) presents to a cluster that trusts Tower's
        # cluster: one value for all of them (tower.audience, default hangar-tower), never a per-cluster name.
        "TOWER_AUDIENCE": str(g("tower.audience", None) if g("tower.audience", None) is not None else "hangar-tower"),
        # Where Tower's issuer serves its keys, from the one helper (apronlib.jwks_url, by tower.issuerType). Clearance's
        # foreignCluster.jwksURL and the Autopilot gateway's TOWER_JWKS_URL read it; nothing else builds the path.
        # Only where Tower is set (tower.cluster), as `apron check` validates: a cluster with no Tower has no key set to name.
        "TOWER_JWKS_URL": (jwks_url(g("tower.issuer", ""), g("tower.issuerType", ""), g("tower.jwksUrl", ""), "tower")
                           if g("tower.cluster", "") else ""),
        "TOWER_NAMESPACE": g("tower.namespace"),
        "TOWER_BASE_URL": g("tower.baseUrl", ""),
        "TOWER_HOST_ALIAS_IP": g("tower.hostAliasIP", ""),
        **tower_user_tokens(g),
        # What Tower may read beyond `view` and crossplane-browse, from the one list in hack/tower_reads.py: the in-cluster
        # role (66-tower-access) and the federated user's role on every remote (00-bootstrap/backstage-ingestor-rbac).
        "TOWER_CATALOG_RULES": catalog_rules(),
        **autopilot_go_tokens(g),
        **traefik_lb_tokens(g),
        **ci_tokens(g),
        "AWS_ACCOUNT_ID": g("aws.accountId", ""),
        # Who may sign in to Clearance as a person (D19 interim: people-dex's GitHub logins), comma-separated; empty
        # lets nobody in.
        "AUTOPILOT_PEOPLE": ",".join(g("autopilot.people", None) or []),
        "AUTOPILOT_PEOPLE_PRINCIPALS": ",".join(f"user:{p}" for p in (g("autopilot.people", None) or [])),
        # Images a definition's runtime.image may pin beyond the runtime catalog (custom: an image built for an agent's
        # own repo), globs, e.g. ghcr.io/<owner>/*@sha256:*: the gateway checks definitions against them and clearance-api
        # lists them at GET /v1/runtimes for New agent. Empty: catalog images only.
        "AUTOPILOT_CUSTOM_IMAGES": ",".join(g("autopilot.customImages", None) or []),
        # Autopilot's hardened sandbox tier (autopilot.hardenedRuntime): function-agentrun's HANGAR_RUNTIME_CLASSES, the
        # same key that renders 55-autopilot/sandbox-runtime/. "{}" when unset: hardened runs are Rejected.
        "AUTOPILOT_RUNTIME_CLASSES": json.dumps({"hardened": g("autopilot.hardenedRuntime")}, separators=(",", ":"))
        if g("autopilot.hardenedRuntime", None) else "{}",
        # Glidepath's admin-owned release-signing policy (glidepath ADR-0027): YAML flow lists, "[]" when unset.
        "RELEASE_SIGNERS": json.dumps(list(g("releaseSigning.signers", None) or [])),
        "RELEASE_MERGERS": json.dumps(list(g("releaseSigning.mergers", None) or [])),
        # Apps whose GitHub-merge path is on, as a YAML flow map ("{}" when unset).
        "RELEASE_SIGNING_APPS": json.dumps(
            {a: {"githubMerge": {"enabled": True}} for a in (g("releaseSigning.githubMergeApps", None) or [])}
        ),
        # Glidepath's change-management gate (glidepath docs/admin/change-management.md); rendered only when set.
        "ITSM_PROVIDER": g("itsm.provider", ""),
        "ITSM_WEBHOOK_URL": g("itsm.webhookUrl", ""),
        # Glidepath's Ground/Flight registries and promotion (glidepath ADR-0029), YAML flow maps. Unset = the catalog
        # chart's defaults: ghcr.io under the GitHub owner for both, promotion and digest pinning off.
        "GLIDEPATH_REGISTRIES": json.dumps({
            zone: {"host": g(f"registries.{zone}.host", "") or "ghcr.io", "namespace": g(f"registries.{zone}.namespace", "") or ""}
            for zone in ("ground", "flight")
        }),
        # The pull-only registry credential (only used under `#@if registries.pullCredentialKey`, so an unset key renders nothing).
        "GLIDEPATH_REGISTRY_PULL_KEY": json.dumps(registry_pull_key(g)),
        "GLIDEPATH_PROMOTION": json.dumps({
            "enabled": bool(g("promotion.enabled", False)),
            "pinDigest": bool(g("promotion.pinDigest", False)),
            # The Flight promoter's dispatch repo (glidepath ADR-0029 phase 2), only when set.
            **({"promoter": {"repo": g("promotion.promoter.repo")}} if g("promotion.promoter.repo", "") else {}),
            # Who writes the gate ledger (glidepath promotion.gateLedger.writer, pipeline trust T4, W-8), only when set: unset
            # renders no key, so the catalog's own default (direct) stands and the render is unchanged.
            **({"gateLedger": {"writer": gate_ledger_writer(g)}} if gate_ledger_writer(g) else {}),
        }),
        "GLIDEPATH_PROMOTER_REPO": g("promotion.promoter.repo", ""),
        # Glidepath's per-app guardrail overrides ({app: {gate: {required: false}}}), a YAML flow map ("{}" when unset);
        # the catalog chart validates it (sast/provenance/image-promotion never advisory).
        "GLIDEPATH_GUARDRAIL_OVERRIDES_BY_APP": json.dumps(g("releaseGuardrailOverridesByApp", None) or {}),
        # Glidepath's per-cluster guardrail overrides ({gate: {required: bool}}), a YAML flow map ("{}" when unset, and the
        # catalog's key is then not rendered at all: a cluster that sets none renders byte-for-byte what it did before).
        "GLIDEPATH_GUARDRAIL_OVERRIDES": json.dumps(g("releaseGuardrailOverrides", None) or {}),
        # The catalog's gateReports ({transport: configmap|log}), a YAML flow map ("{}" when unset, and the catalog's key is then not
        # rendered at all: only used under `#@if glidepath.gateReports.transport`, so an unset cluster renders what it did before).
        "GLIDEPATH_GATE_REPORTS": json.dumps({"transport": gate_reports_transport(g)} if gate_reports_transport(g) else {}),
        # Pipelines-as-Code's application-name (the check runs' name prefix), quoted: PaC's ConfigMap and the
        # glidepath-catalog's pipelinesAsCode.applicationName, which must match (glidepath docs/admin/github-app.md).
        "PAC_APPLICATION_NAME": json.dumps(g("pipelinesAsCode.applicationName", None) or "Glidepath"),
        **flight_admission_tokens(g),
        "CERT_NAMES_ACTIONS": cert_names(g)["CERT_NAMES_ACTIONS"],
        **glidepath_run_tokens(g),
        # Kyverno's TTL cleanup interval (chart key features.ttlController.reconciliationInterval, chart default 1m) and the
        # AgentRun reaper's cron schedule (offset so it does not fire with the other platform CronJobs).
        "KYVERNO_TTL_INTERVAL": cron_free_duration(g("kyverno.ttlReconciliationInterval", "") or "1m", "kyverno.ttlReconciliationInterval"),
        # API-load knobs (docs/control-plane-tuning.md, "Argo CD and Kyverno API load"): each is only used under its #@if, so an
        # unset key renders what it did before. A value that is set but malformed is refused here.
        **api_load_tokens(g),
        # argocd.webhook (docs/control-plane-tuning.md, "GitHub webhook"): only used under `#@if argocd.webhook.enabled`.
        **argocd_webhook_tokens(v, g),
        "AGENTRUN_REAPER_SCHEDULE": cron_schedule(g("autopilot.reaperSchedule", "") or "7-59/10 * * * *", "autopilot.reaperSchedule"),
        **signing_tokens(v, g),
        **clearance_tokens(g),
        **clearance_product_domain_tokens(g),
        **clearance_tls_tokens(g),
        **cluster_ca_tokens(g),
        **clearance_slack_tokens(v, g),
        **clearance_vanta_mock_tokens(v, g),
        **clearance_gate_tokens(g),
        **clearance_ledger_tokens(g),
        **clearance_witness_tokens(g),
        **clearance_observe_tokens(v, g),
        **clearance_observe_aws_tokens(g),
        **clearance_targets_tokens(v, g),
        **clearance_attest_tokens(v, g),
        **clearance_admission_tokens(g),
        **rollout_order_tokens(g),
        "AIRFRAME_CATALOG_VERSION": g("versions.airframe.catalog"),
        "AIRFRAME_REGISTRY_VERSION": g("versions.airframe.clusterRegistry"),
        "AIRFRAME_ANALYSIS_VERSION": g("versions.airframe.analysisCatalog"),
        "AIRFRAME_CHART_VERSION": g("versions.airframe.defaultChart"),
        "GLIDEPATH_VERSION": g("versions.glidepath"),
        # trust-manager's chart (and its image's tag) and image index digest (components.trustManager; versions.yaml).
        "TRUST_MANAGER_CHART_VERSION": g("versions.trustManager.chart", ""),
        "TRUST_MANAGER_IMAGE_DIGEST": g("versions.trustManager.imageDigest", ""),
        # The public-CA package image trust-manager's default package loads (Bundle useDefaultCAs); read only where it is on.
        "TRUST_MANAGER_PACKAGE_IMAGE_DIGEST": g("versions.trustManager.packageImageDigest", ""),
        # certManager.dns01RecursiveNameservers as the chart's comma list (host:port,...). Only under its #@if in the
        # cert-manager Application; unset, the chart's default (the pod's resolv.conf) applies and nothing renders.
        "CERT_MANAGER_DNS01_RECURSIVE_NAMESERVERS": ",".join(str(x) for x in (g("certManager.dns01RecursiveNameservers") or [])),
        "ARGOCD_CHART_VERSION": g("versions.argocdChart"),
        "ARGOCD_IMAGE_TAG": g("versions.argocdImageTag"),
        "CNPG_REPLICAS": g("cnpg.replicas"),
        "OBSERVABILITY_FULL": "true" if g("observability.full") else "false",
        "XR_NAMESPACE_SUFFIX": "cicd" if v["isControlPlane"] else "xrs",
        "XR_APP_NAMESPACE": "argocd" if v["isControlPlane"] else "argocd-apps",
        "CALICO_VERSION": g("runtime.cni.version", ""),
        "KIND_POD_SUBNET": g("runtime.kind.podSubnet", ""),
        "KIND_MAX_PODS": g("runtime.kind.maxPods", ""),
        "KIND_HOST_HTTP_PORT": g("runtime.kind.hostHttpPort", ""),
        "KIND_HOST_HTTPS_PORT": g("runtime.kind.hostHttpsPort", ""),
        "CP_LEASE_DURATION": g("runtime.controlPlane.leaderElection.leaseDuration", ""),
        "CP_RENEW_DEADLINE": g("runtime.controlPlane.leaderElection.renewDeadline", ""),
        "CP_RETRY_PERIOD": g("runtime.controlPlane.leaderElection.retryPeriod", ""),
        # tenantOnboarding.deleteGuard (W-46 (d)): the binding's validationActions and the controller's username. Only used
        # in the tenant-onboarding chart's delete-guard.yaml, rendered only with tenantOnboarding.deleteGuard.enabled.
        **{k: x for k, x in tenant_delete_guard(g).items() if not k.startswith("_")},
        # tenantOnboarding.syncPaused and clearance.gate.migration: only under their #@if lines in the tenant-onboarding template.
        **{k: x for k, x in tenant_sync_paused_flags(g).items() if not k.startswith("_")},
        **tenant_window_tokens(g),
    }
    return {k: ("" if x is None else str(x)) for k, x in t.items()}


def autopilot_go_selected(g):
    """True when the Go gateway renders: autopilot.gateway.implementation is go, the default with components.autopilot (apronlib)."""
    return (g("autopilot.gateway.implementation", None) or "python") == "go"


# The Go gateway's in-cluster address (gateway-go.yaml: Service autopilot-gateway, port mcp 8080). Its own principal is
# apronlib.AUTOPILOT_GATEWAY_PRINCIPAL.
AUTOPILOT_GATEWAY_URL = "http://autopilot-gateway.autopilot-system.svc:8080"


def autopilot_preflight(g):
    """Glidepath's `preflight-` PR check against the Go gateway (autopilot.gateway.go.preflight.*; README, "Preflight"), opt-in.
    On only with components.autopilot, the Go gateway and preflight.enabled true. Off, nothing it adds is rendered: the catalog's
    agentPreflight block and the gateway's ingress rule sit under `#@if _autopilotPreflight`, and the delegates and Clearance
    auditors are what they were."""
    p = "autopilot.gateway.go.preflight"
    on = bool(g("components.autopilot", False)) and autopilot_go_selected(g) and g(f"{p}.enabled", False) is True
    return {"on": on,
            "namespaces": [str(x) for x in (g(f"{p}.namespaces", None) or [])] if on else [],
            "onBehalfOf": str(g(f"{p}.onBehalfOf", "") or "") if on else "",
            "auditor": on and g(f"{p}.clearanceAuditor", False) is True,
            "sessionReader": on and g(f"{p}.clearanceSessionReader", False) is True}


def autopilot_provider_version(g):
    """The version the Clearance core registers for the Autopilot gateway: it must be the image's own tag, which the
    gateway reports (AUTOPILOT_GATEWAY_VERSION) when it publishes its definitions."""
    if autopilot_go_selected(g):
        # autopilot.gateway.go.registeredVersion holds the registration where it is (the switch then does not touch the Clearance
        # Application, so the core is not restarted by it); unset: the Go image's tag, as before.
        return g("autopilot.gateway.go.registeredVersion", "") or g("autopilot.gateway.go.tag", "") or g("versions.autopilot.gateway")
    return g("versions.autopilot.gateway")


def autopilot_go_tokens(g):
    """The Go gateway's settings (autopilot.gateway.go.*; docs/clusters-file.md). Always computed, rendered only by the
    templates MANIFEST selects when autopilot.gateway.implementation is go, the default (55-autopilot/gateway/*-go.yaml)."""
    go = "autopilot.gateway.go"
    lst = lambda k: ",".join(str(x) for x in (g(f"{go}.{k}", None) or []))  # noqa: E731
    host, owner = g("registry.host", ""), g("registry.owner", "")
    tag, digest = g(f"{go}.tag", "") or "", g(f"{go}.digest", "") or ""
    names = g(f"{go}.agentXRs.names", None) or {}
    tower = g("tower.cluster", "")
    tower_sa = f"{tower}/{g('tower.namespace', '')}/backstage-ingestor" if tower else ""
    people = [f"user:{p}" for p in (g("autopilot.people", None) or [])]
    rules = lambda cidrs: json.dumps([{"ipBlock": {"cidr": c}} for c in cidrs])  # noqa: E731
    pf = autopilot_preflight(g)
    return {
        "AUTOPILOT_GO_IMAGE": f"{host}/{owner}/autopilot-gateway-go:{tag}@{digest}" if tag and digest else "",
        # The secret the read API's DSN comes from (key uri): by default the one the Python read API already uses
        # (templates/55-autopilot/gateway/postgres.yaml, a CNPG-managed read-only role that passes the Go API's role check).
        # The migrate Job's name carries the image (a Job's pod template is immutable): a new image is a new Job.
        "AUTOPILOT_GO_MIGRATE_JOB": ("autopilot-gateway-migrate-" + re.sub(r"[^a-z0-9]+", "-", tag.removeprefix("gateway-go-").lower()).strip("-")
                                     + "-" + digest.removeprefix("sha256:")[:8]) if tag and digest else "",
        "AUTOPILOT_GO_READER_SECRET": g(f"{go}.readerSecret", "") or "autopilot-pg-reader",
        "AUTOPILOT_GO_BROKER_URL": g(f"{go}.brokerUrl", "") or "",
        "AUTOPILOT_GO_GITHUB_OWNERS": lst("githubOwners"),
        "AUTOPILOT_GO_AIRFRAME_OWNER": g(f"{go}.airframeOwner", "") or "",
        "AUTOPILOT_GO_UPPER_CLUSTERS": lst("airframeUpperClusters"),
        "AUTOPILOT_GO_XR_NAMESPACES": lst("agentXRs.namespaces"),
        "AUTOPILOT_GO_XR_NAMES": ",".join(f"{k}={v}" for k, v in sorted(names.items())),
        # Who may act for a person: Tower's backend (when there is a Tower) and any more the cluster names.
        "AUTOPILOT_GO_DELEGATES": ",".join(([tower_sa] if tower_sa else []) + list(g(f"{go}.delegates", None) or [])),
        # The gateway's own (serve, not the read API): the same, then with preflight on each cicd namespace's pipeline-runner, the
        # service account Glidepath's preflight Task runs as (one entry per namespace: Go takes a glob only in the last segment).
        "AUTOPILOT_GO_SERVE_DELEGATES": ",".join(([tower_sa] if tower_sa else []) + list(g(f"{go}.delegates", None) or [])
                                                 + [f"{ns}/pipeline-runner" for ns in pf["namespaces"]]),
        # Preflight (under `#@if _autopilotPreflight` only): the catalog's agentPreflight values and the gateway's ingress rule.
        "AUTOPILOT_PREFLIGHT_GATEWAY_URL": AUTOPILOT_GATEWAY_URL if pf["on"] else "",
        "AUTOPILOT_PREFLIGHT_ON_BEHALF_OF": pf["onBehalfOf"],
        "AUTOPILOT_PREFLIGHT_NAMESPACES": json.dumps(pf["namespaces"]),
        "AUTOPILOT_GO_NOTIFIERS": ",".join(([tower_sa] if tower_sa else []) + list(g(f"{go}.notifiers", None) or [])),
        "AUTOPILOT_GO_AUDITORS": ",".join(people + list(g(f"{go}.auditors", None) or [])),
        # NetworkPolicy egress: the API server's addresses (cluster-specific, so said, never guessed) and any more.
        "AUTOPILOT_GO_API_SERVER_RULES": rules(g(f"{go}.egress.apiServerCIDRs", None) or []),
        "AUTOPILOT_GO_EXTRA_EGRESS_RULES": rules(g(f"{go}.egress.extraCIDRs", None) or []),
    }


def tower_user_tokens(g):
    """The Kubernetes user Tower's ServiceAccounts become on a cluster that trusts Tower's cluster.

    tower.trust structured (kubeadm/kind/kiac): 00-bootstrap/cluster-identity's JWT authenticator maps the token to
    hangar:<tower cluster>:<serviceAccount>. tower.trust eks-oidc (EKS, which takes no API server flags): an EKS OIDC
    identity provider config for Tower's cluster's issuer, usernameClaim sub and usernamePrefix hangar:<tower cluster>:,
    so the user is hangar:<tower cluster>:system:serviceaccount:<namespace>:<serviceAccount>."""
    tower, ns = g("tower.cluster", "") or "", g("tower.namespace", "") or ""
    eks = (g("tower.trust", "") or "structured") == "eks-oidc"

    def user(namespace, sa):
        if not tower:
            return ""
        return f"hangar:{tower}:system:serviceaccount:{namespace}:{sa}" if eks else f"hangar:{tower}:{sa}"
    return {
        "TOWER_USER_INGESTOR": user(ns, "backstage-ingestor"),
        "TOWER_USER_ACTOR": user(ns, "tower-actor"),
        "TOWER_USER_PROMETHEUS": user("observability", "kube-prometheus-stack-prometheus"),
    }


def ci_tokens(g):
    """AW-1: the CI values runtimes/<type>.yaml owns. The affinity assistant's zone is <runtime.eks.region><ci.zoneSuffix>
    and is only used under `#@if ci.pinZone`; the token is empty for a runtime that does not pin."""
    zone = (str(g("runtime.eks.region", "") or "") + str(g("ci.zoneSuffix", "") or "")) if g("ci.pinZone", False) is True else ""
    return {"CI_COSCHEDULE": str(g("ci.coschedule", "disabled")), "CI_ZONE": zone,
            "NETPOL_CILIUM_ENTITY": "true" if g("networkPolicy.ciliumEntity", True) is not False else "false",
            "CI_FSGROUP": str(g("ci.workspaceFsGroup", 65532))}


def traefik_lb_tokens(g):
    """Traefik's Service on a cloud load balancer (runtime eks): EKS Auto Mode's NLB, TLS ending at the NLB with an ACM
    certificate and forwarded to Traefik's plain-HTTP entrypoint, reachable only from traefik.loadBalancer.sourceRanges."""
    return {
        "TRAEFIK_LB_CLASS": g("traefik.loadBalancer.class", "") or "",
        "TRAEFIK_LB_SCHEME": g("traefik.loadBalancer.scheme", "") or "internet-facing",
        # AW-1: runtime-owned (runtimes/eks.yaml); empty for a runtime that does not state them, where they are never used
        # (a certificateArn without them is refused by apron check).
        "TRAEFIK_LB_TARGET_TYPE": g("traefik.loadBalancer.targetType", "") or "",
        "TRAEFIK_LB_ALPN_POLICY": g("traefik.loadBalancer.alpnPolicy", "") or "",
        "TRAEFIK_LB_CERT_ARN": g("traefik.loadBalancer.certificateArn", "") or "",
        "TRAEFIK_LB_SOURCE_RANGES": json.dumps(list(g("traefik.loadBalancer.sourceRanges", None) or [])),
    }


def signing_tokens(v, g):
    """The Hangar signing PKI (C-2a, docs/signing-pki.md): the public chain and trusted root from signing-pki/, read only
    while the flag that uses each is on, and where Clearance's keyless attestation finds the platform's Fulcio and Rekor."""
    return {
        "SIGNING_FULCIO_CHAIN": signing_file(v, "fulcio-chain.pem") if g("signing.managedKeys") else "",
        "SIGNING_TRUSTED_ROOT": signing_file(v, "trusted-root.json") if g("signing.trustedRoot") else "",
        "CLEARANCE_FULCIO_URL": g("clearance.attestation.fulcioUrl", "") or "http://fulcio-server.fulcio-system.svc",
        "CLEARANCE_REKOR_URL": g("clearance.attestation.rekorUrl", "") or "http://rekor-server.rekor-system.svc",
        "CLEARANCE_ATTEST_AUDIENCE": g("clearance.attestation.audience", "") or "sigstore",
    }


def clearance_tokens(g):
    """Clearance as its own component (55-clearance, spec R-7): the clearance chart's pins and its values, from
    cluster.yaml's clearance: block. Each key falls back to the autopilot: key that configured Clearance before the
    split, so a cluster.yaml written for the old layout renders the same people and workflows. Lists render as YAML
    flow lists (JSON) for the Application's valuesObject."""
    c = lambda k, d=None: g(f"clearance.{k}", None) if g(f"clearance.{k}", None) is not None else d  # noqa: E731
    people = c("people", g("autopilot.people", None)) or []
    workflows = c("githubWorkflows", g("autopilot.githubWorkflows", None)) or []
    tower = g("tower.cluster", "")
    tower_sa = f"{tower}/{g('tower.namespace')}/backstage-ingestor" if tower else ""
    foreign = ([f"{g('tower.namespace')}/backstage-ingestor"] if tower else []) + list(c("foreignServiceAccounts", []) or [])
    # The target registry's publishers (docs/clearance-map.md): one provider per source, with the right to publish that
    # source's targets and nothing else; the remote ones are Tower's cluster's tokens, so their account is a foreign one.
    fleet_clusters = list(g("fleetForeignClusters", None) or [])
    if fleet_clusters:
        chart = str(g("versions.clearance.chart"))
        m = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)", chart)
        if not m or tuple(int(x) for x in m.groups()) < FOREIGN_CLUSTERS_MIN_CHART:
            raise ApronError(f"the fleet names clusters the core must trust (clusters.yaml clearance.gate), which needs versions.clearance.chart 0.58.0 or later (CLEARANCE_FOREIGN_CLUSTERS), not {chart}")
    pubs = targets_publishers(g)
    publishers = [{"name": f"targets-{x['cluster']}", "version": str(g("versions.clearance.chart")),
                   "principals": [f"{x['namespace']}/clearance-targets" if not x["remote"]
                                  else f"{x['cluster']}/{x['namespace']}/clearance-targets"],
                   # `"kinds": []` grants no record kinds (Clearance 0.46.0+, clearance#158; an ABSENT kinds still means
                   # every non-observation kind): the publisher may only PUT its own source's targets.
                   "kinds": [], "targets": [x["cluster"]]} for x in pubs]
    for ns in sorted({x["namespace"] for x in pubs if x["remote"]}):
        foreign.append(f"{ns}/clearance-targets")
    foreign_clusters = []
    if fleet_clusters:
        if tower:
            foreign_clusters.append({"cluster": tower, "issuer": g("tower.issuer", ""),
                                     "jwksURL": jwks_url(g("tower.issuer", ""), g("tower.issuerType", ""), g("tower.jwksUrl", ""), "tower"),
                                     "serviceAccounts": foreign})
        for e in fleet_clusters:
            # A fleet record for Tower's own cluster merges into Tower's entry (one issuer, one cluster name: the core refuses repeats).
            same = [x for x in foreign_clusters if x["cluster"] == e["cluster"] or x["issuer"] == e["issuer"]]
            if not same:
                foreign_clusters.append(e)
            elif same[0]["cluster"] != e["cluster"] or same[0]["issuer"] != e["issuer"]:
                raise ApronError(f"the fleet's record for {e['cluster']} (issuer {e['issuer']}) conflicts with {same[0]['cluster']} (issuer {same[0]['issuer']}): one cluster name, one issuer")
            else:
                same[0]["serviceAccounts"] = list(dict.fromkeys(same[0]["serviceAccounts"] + e["serviceAccounts"]))
    flight = g("registries.flight.namespace", "") or ""
    flight_default = [f"{g('registries.flight.host', '') or 'ghcr.io'}/{flight}/"] if flight else []
    registries = c("trustedRegistries", flight_default) or []
    for r in registries:
        if not str(r).endswith("/"):
            raise ApronError(f"clearance.trustedRegistries: {r!r} must end in '/' (the core's check is a prefix test)")
    return {
        "CLEARANCE_CHART_VERSION": g("versions.clearance.chart"),
        "CLEARANCE_IMAGE_DIGEST": g("versions.clearance.imageDigest"),
        # The namespace the chart installs into: clearance-system unless clearance.namespace says otherwise (R-10d moved
        # hangar-dev's core, clearance-pg and the ledger volume there from autopilot-system).
        "CLEARANCE_NAMESPACE": c("namespace", "clearance-system"),
        # The Autopilot gateway's pod label app.kubernetes.io/name, the one place the core's and the api's NetworkPolicies
        # (and the pg_dump job's) learn it. The gateway stays in autopilot-system, a different namespace from the core's,
        # so each rule is a namespaceSelector plus this podSelector.
        # The Autopilot gateway's and read API's Clearance URLs and CA (autopilot.gateway.clearanceCoreURL, clearanceApiURL,
        # clearanceCAConfigMap; https and hangar-cluster-ca by default with the cluster CA, apronlib.clearance_https_defaults).
        # The CA is read only under `#@if autopilot.gateway.clearanceCAConfigMap`.
        "AUTOPILOT_CLEARANCE_CORE_URL": (_client_setting(g, "autopilot.gateway.clearanceCoreURL", f"http://clearance-core.{c('namespace', 'clearance-system')}.svc:8080") if g("components.autopilot", False) else f"http://clearance-core.{c('namespace', 'clearance-system')}.svc:8080"),
        "AUTOPILOT_CLEARANCE_API_URL": (_client_setting(g, "autopilot.gateway.clearanceApiURL", f"http://clearance-api.{c('namespace', 'clearance-system')}.svc:8080") if g("components.autopilot", False) else f"http://clearance-api.{c('namespace', 'clearance-system')}.svc:8080"),
        "AUTOPILOT_CLEARANCE_CA_CONFIGMAP": (_client_setting(g, "autopilot.gateway.clearanceCAConfigMap", "") if g("components.autopilot", False) else ""),
        # The Glidepath catalog's agentGates.clearanceUrl and clearanceCAConfigMap (glidepath.clearanceUrl, glidepath.clearanceCAConfigMap;
        # https 8443 and hangar-cluster-ca by default with the cluster CA). Empty when unset (the chart's own default).
        "GLIDEPATH_CLEARANCE_URL": (_client_setting(g, "glidepath.clearanceUrl", f"http://clearance-core.{c('namespace', 'clearance-system')}.svc.cluster.local:8080") if g("components.glidepath", False) else f"http://clearance-core.{c('namespace', 'clearance-system')}.svc.cluster.local:8080"),
        "GLIDEPATH_CLEARANCE_CA_CONFIGMAP": (_client_setting(g, "glidepath.clearanceCAConfigMap", "") if g("components.glidepath", False) else ""),
        "CLEARANCE_GATEWAY_POD_NAMES": json.dumps(list(c("gatewayPodNames", None) or ["autopilot-gateway"])),
        # The nightly pg_dump of clearance-pg (clearance-config backup.yaml, clearance.backup.enabled): cron schedule,
        # how many dumps the PVC keeps, and its size.
        "CLEARANCE_BACKUP_SCHEDULE": str(g("clearance.backup.schedule", "") or "17 2 * * *"),
        "CLEARANCE_BACKUP_KEEP": str(g("clearance.backup.keep", "") or 7),
        "CLEARANCE_BACKUP_STORAGE_SIZE": str(g("clearance.backup.storageSize", "") or "5Gi"),
        # clearance-pg's sizing (clearance-config postgres.yaml): clearance.postgres.* in cluster.yaml. `parameters` is merged
        # over the defaults key by key; primaryLease is the CNPG instance manager's lease timing (CNPG 1.30 .spec.primaryLease).
        "CLEARANCE_PG_CPU_REQUEST": str(g("clearance.postgres.cpuRequest", "") or "250m"),
        "CLEARANCE_PG_MEMORY_REQUEST": str(g("clearance.postgres.memoryRequest", "") or "512Mi"),
        "CLEARANCE_PG_MEMORY_LIMIT": str(g("clearance.postgres.memoryLimit", "") or "768Mi"),
        "CLEARANCE_PG_PARAMETERS": json.dumps({str(k): str(v) for k, v in {
            "shared_buffers": "128MB", "effective_cache_size": "384MB", "work_mem": "8MB",
            **(g("clearance.postgres.parameters", None) or {})}.items()}),
        "CLEARANCE_PG_PRIMARY_LEASE": json.dumps({k: int(v) for k, v in {
            "leaseDurationSeconds": 60, "renewDeadlineSeconds": 40, "retryPeriodSeconds": 15,
            **(g("clearance.postgres.primaryLease", None) or {})}.items()}),
        # The registered runtime provider: the Autopilot gateway's service account (55-autopilot gateway.yaml).
        "CLEARANCE_PROVIDERS": json.dumps([{"name": "autopilot-gateway", "version": autopilot_provider_version(g),
                                            "principals": ["autopilot-system/autopilot-gateway"],
                                            # it publishes its cluster-pinned definitions (PUT /v1/definitions)
                                            "definitions": True}] + publishers + list(c("extraProviders", []) or [])),
        "CLEARANCE_FOREIGN_SERVICE_ACCOUNTS_LIST": json.dumps(foreign),
        # AW-7: CLEARANCE_FOREIGN_CLUSTERS, the clusters the fleet's records say run the gate (apronlib.fleet_foreign_clusters).
        # Used under `#@if fleetForeignClusters` only. Tower's cluster is one entry of it then (the core refuses the same issuer in
        # the single form and the list), with the single form's service accounts; with no fleet entries the single form is what renders.
        "CLEARANCE_FOREIGN_CLUSTERS_JSON": json.dumps(foreign_clusters),
        "CLEARANCE_FEED_READERS_LIST": json.dumps(list(c("feedReaders", []) or [])),
        "CLEARANCE_VERIFIERS_LIST": json.dumps(["app-*-cicd/pipeline-runner"] + [f"github:{w}" for w in workflows]
                                               + list(c("verifiers", []) or [])),
        "CLEARANCE_DELEGATES_LIST": json.dumps(([tower_sa] if tower_sa else []) + list(c("delegates", []) or [])),
        "CLEARANCE_NOTIFIERS_LIST": json.dumps(([tower_sa] if tower_sa else []) + list(c("notifiers", []) or [])),
        # Machine pollers that read coverage and observations only (clearance 0.41.1 api.observationReaders): Tower's backend.
        "CLEARANCE_OBSERVATION_READERS_LIST": json.dumps(([tower_sa] if tower_sa else []) + list(c("observationReaders", []) or [])),
        "CLEARANCE_PEOPLE_LIST": json.dumps(list(people)),
        "CLEARANCE_ADMINS_LIST": json.dumps([f"user:{p}" for p in (c("admins", people) or [])]),
        # extraAuditors are principal globs appended verbatim (a service account, not a user:), e.g. the AWS collector's
        # "clearance-system/clearance-observe-aws", which reads clearance-api for outcomes.
        # autopilot.gateway.go.preflight.clearanceAuditor (opt-in, a lab's): the Go gateway's own principal last, so a Preflight
        # score can read the paths a run touched from clearance-api. It reads all evidence; preflight.clearanceSessionReader is the
        # narrower read (CLEARANCE_SESSION_READERS_LIST).
        "CLEARANCE_AUDITORS_LIST": json.dumps([f"user:{p}" for p in (c("auditors", people) or [])]
                                              + [str(a) for a in (c("extraAuditors", []) or [])]
                                              + ([AUTOPILOT_GATEWAY_PRINCIPAL] if autopilot_preflight(g)["auditor"] else [])),
        # autopilot.gateway.go.preflight.clearanceSessionReader (opt-in, chart 0.76.0+): the same principal as a session reader
        # instead, which reads only the evidence of the tasks it opened (rendered under `#@if _autopilotSessionReader`).
        "CLEARANCE_SESSION_READERS_LIST": json.dumps([AUTOPILOT_GATEWAY_PRINCIPAL] if autopilot_preflight(g)["sessionReader"] else []),
        "CLEARANCE_GITHUB_WORKFLOWS_LIST": json.dumps(list(workflows)),
        "CLEARANCE_RUNTIME_IMAGES_LIST": json.dumps(list(g("autopilot.customImages", None) or [])),
        "CLEARANCE_TRUSTED_REGISTRIES_LIST": json.dumps(list(registries)),
        "CLEARANCE_PROTECTED_ENVIRONMENTS_LIST": json.dumps(list(c("protectedEnvironments", []) or [])),
        "CLEARANCE_GATE_OUTSIDE_GROUPS_LIST": json.dumps(list(c("gateOutsideGroups", ["group:default/admins"]))),
        "CLEARANCE_GATE_RELEASE_STAMPS_LIST": json.dumps(list(c("gateReleaseStamps", ["/metadata/labels/app.kubernetes.io~1version", "/spec/template/metadata/labels/app.kubernetes.io~1version", "/metadata/annotations/hangar.io~1release-id"]))),
        # The web UI's egress to its IdP (clearance.web.enabled): NetworkPolicy has no host names, so the CIDRs the IdP's
        # host (dex.<domain>, through the Gateway) resolves to; default anywhere on 443, like the core's own JWKS egress.
        "CLEARANCE_WEB_IDP_PEERS": json.dumps([{"ipBlock": {"cidr": str(x)}} for x in (c("web", {}) or {}).get("idpCidrs", None) or ["0.0.0.0/0"]]),
        # clearance-api's coverage result cache (clearance chart api.coverageCacheSeconds, 0.51.0+; 0 to 300): off unless
        # clearance.api.coverageCacheSeconds is set above 0; the template renders the key only then (see TOKENS.md).
        "CLEARANCE_API_COVERAGE_CACHE_SECONDS": str(int((c("api", {}) or {}).get("coverageCacheSeconds", 0) or 0)),
        # The core's startup probe budget (chart core.startupSeconds, default 300): rendered only when clearance.core.startupSeconds is set.
        "CLEARANCE_CORE_STARTUP_SECONDS": str(int((c("core", {}) or {}).get("startupSeconds", 0) or 0)),
        # The core's resources (chart core.resources): only the keys clearance.core.resources sets, as one flow mapping; Helm
        # merges them over the chart's defaults. Only under `#@if clearance.core.resources`.
        "CLEARANCE_CORE_RESOURCES": core_resources((c("core", {}) or {}).get("resources")),
        # The core's opt-in metrics listener and alerts (chart core.metricsListen, core.alerts.*; clearance 0.65.0, FS-7/FS-8): only the
        # keys cluster.yaml sets. Used only under `#@if clearance.core.metricsListen` and `#@if clearance.core.alerts`.
        "CLEARANCE_CORE_METRICS_LISTEN": json.dumps(str((c("core", {}) or {}).get("metricsListen", "") or "")),
        "CLEARANCE_CORE_ALERTS": core_alerts((c("core", {}) or {}).get("alerts"), g("components.observability", False) is True),
        # Who may scrape that listener (chart networkPolicy.core.metricsFrom; A-27 c): clearance.core.metricsFrom, else Apron's
        # own Prometheus when components.observability is on, else []. Only under `#@if clearance.core.metricsListen`.
        "CLEARANCE_CORE_METRICS_FROM": json.dumps(core_metrics_from((c("core", {}) or {}).get("metricsFrom"),
                                                                    g("components.observability", False) is True)),
        # The Clearance GitHub App's id (public; its key and webhook secret stay in Infisical).
        "CLEARANCE_GITHUB_APP_ID": str(c("githubAppId", "") or ""),
    }



def core_resources(over):
    """clearance.core.resources as a nested flow mapping of only the keys it sets, {requests: {cpu: 500m}, limits: {memory:
    512Mi}}; empty sections are left out. Helm merges it over the chart's core.resources, so every unset key keeps the
    chart's default. check.py has already refused unknown keys and malformed quantities."""
    parts = {s: flow_map({k: str(q) for k, q in v.items()}) for s, v in (over or {}).items() if v}
    return flow_map(parts)


# Apron's own Prometheus (40-observability/kube-prometheus-stack): the operator labels its pods app.kubernetes.io/name=prometheus,
# and its default ruleSelector loads only PrometheusRules labelled release=kube-prometheus-stack (that file's header).
OWN_PROMETHEUS_PEER = {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "observability"}},
                       "podSelector": {"matchLabels": {"app.kubernetes.io/name": "prometheus"}}}
OWN_PROMETHEUS_RULE_LABELS = {"release": "kube-prometheus-stack"}


def core_metrics_from(over, own_prometheus):
    """clearance.core.metricsFrom (NetworkPolicy peers) as given; unset, Apron's own Prometheus where components.observability
    installs it, else none. check.py has already refused a malformed list, and alerts with nobody allowed to scrape."""
    if over is not None:
        return list(over)
    return [OWN_PROMETHEUS_PEER] if own_prometheus else []


def core_alerts(over, own_prometheus=False):
    """clearance.core.alerts as a flow mapping of only the keys it sets (enabled, labels, verifiedStaleAfter), for the chart's
    core.alerts; Helm merges it over the chart's defaults (off, {}, 50h). Strings and labels are JSON-quoted (valid YAML).
    With the alerts on, no labels set and Apron's own Prometheus installed, the labels default to the one its ruleSelector
    loads, so the rules are not silently ignored. check.py has already refused unknown keys and the combinations the chart
    refuses."""
    over = over or {}
    parts = {}
    if "enabled" in over:
        parts["enabled"] = "true" if over["enabled"] else "false"
    labels = over.get("labels")
    if labels is None and over.get("enabled") is True and own_prometheus:
        labels = OWN_PROMETHEUS_RULE_LABELS
    if labels:
        parts["labels"] = json.dumps({str(k): str(x) for k, x in labels.items()})
    if over.get("verifiedStaleAfter"):
        parts["verifiedStaleAfter"] = json.dumps(str(over["verifiedStaleAfter"]))
    return flow_map(parts)


def flow_map(d):
    """A YAML flow mapping in the template's own style, {cpu: 50m, memory: 64Mi}; quantities need no quoting."""
    return "{" + ", ".join(f"{k}: {v}" for k, v in d.items()) + "}"

def clearance_product_domain_tokens(g):
    """The product domain (clearance N-7): the core's, the agent's and the audit collector's productDomain and the plugin sidecars'
    CLEARANCE_PRODUCT_DOMAIN, all from clearance.productDomain. Only read under `#@if clearance.productDomain`. No migration step is
    passed (Clearance 0.75.0 release note)."""
    problems = product_domain_problems(g)
    if problems:
        raise ApronError(problems[0])
    return {
        "CLEARANCE_PRODUCT_DOMAIN": str(g("clearance.productDomain", "") or ""),
    }


def clearance_tls_tokens(g):
    """The core's and the API's https listener (clearance chart tls.*, I-43; A-19): clearance.tls.enabled, .plainHttp and
    .gatewayBackendTLS. Only used under `#@if clearance.tls.enabled`, except the routes' backend port, which is 8080 unless the
    Gateway re-encrypts (gatewayBackendTLS), so a cluster that sets none of them renders what it did before. apron check holds
    the combinations (hack/check.py)."""
    cluster_ca = bool(g("components.clusterCA", False))
    plain = g("clearance.tls.plainHttp", None)
    return {
        "CLEARANCE_TLS_PLAIN_HTTP": "false" if plain is False else "true",
        # The cluster CA's ClusterIssuer (components.clusterCA) or, without it, the chart's own namespaced CA (an empty name).
        "CLEARANCE_TLS_ISSUER_REF": json.dumps({"name": "hangar-cluster-ca", "kind": "ClusterIssuer"} if cluster_ca
                                               else {"name": "", "kind": "Issuer"}),
        "CLEARANCE_TLS_ISSUER_DESC": ("the cluster CA (ClusterIssuer hangar-cluster-ca, components.clusterCA)" if cluster_ca
                                      else "the chart's own namespaced CA (no components.clusterCA)"),
        "CLEARANCE_BACKEND_PORT": "8443" if (g("clearance.tls.enabled", False) and g("clearance.tls.gatewayBackendTLS", False)) else "8080",
    }


def cluster_ca_tokens(g):
    """clusterCA.trustedCAs (SEC-7): the Bundle's extra `inLine` sources, so a cluster whose callers reach another cluster's
    Gateway over https trusts that cluster's CA through the ConfigMap they already mount (hangar-cluster-ca). Empty (and only
    used under `#@if clusterCA.trustedCAs`) when unset, so the Bundle renders what it did before."""
    cas = g("clusterCA.trustedCAs", None)
    problems = trusted_ca_problems(cas)
    if problems:
        raise ApronError(problems[0])
    items = []
    for pem in cas or []:
        items.append("    - inLine: |\n" + "\n".join("        " + line for line in pem.strip().split("\n")))
    return {"CLUSTER_CA_TRUSTED_SOURCES": "\n".join(items)}


def clearance_vanta_mock_tokens(v, g):
    """The Vanta test double and clearance-grc pointed at it (docs/clearance-vanta-mock.md). Every token is neutral while
    clearance.vantaMock.enabled is off (and only used under it), so a cluster that does not ask for it renders byte for byte what it
    did before; the values are checked when on."""
    out = {"VANTA_MOCK_IMAGE": "", "CLEARANCE_GRC_IMAGE_DIGEST": "", "VANTA_MOCK_CLIENT_ID": '""', "VANTA_MOCK_EVIDENCE_RESOURCE_ID": '""',
           "VANTA_MOCK_REPORT_RESOURCE_ID": '""', "CLEARANCE_GRC_ENVS": "[]", "CLEARANCE_GRC_LINK_BASE": '""'}
    if g("clearance.vantaMock.enabled", None) is not True:
        return out
    problems = clearance_vanta_mock_problems(v)
    if problems:
        raise ApronError(problems[0])
    k = lambda key: g(f"clearance.vantaMock.{key}")  # noqa: E731
    link = k("linkBase") or f"https://clearance.{g('domain')}"
    out.update({
        "VANTA_MOCK_IMAGE": f"{g('registry.host')}/{g('registry.owner')}/clearance-vanta-mock@{g('versions.clearance.vantaMockImageDigest')}",
        "CLEARANCE_GRC_IMAGE_DIGEST": str(g("versions.clearance.grcImageDigest")),
        "VANTA_MOCK_CLIENT_ID": json.dumps(str(k("clientId"))),
        "VANTA_MOCK_EVIDENCE_RESOURCE_ID": json.dumps(str(k("evidenceResourceId"))),
        "VANTA_MOCK_REPORT_RESOURCE_ID": json.dumps(str(k("reportResourceId"))),
        "CLEARANCE_GRC_ENVS": json.dumps([str(e) for e in k("envs")]),
        "CLEARANCE_GRC_LINK_BASE": json.dumps(str(link)),
    })
    return out


def clearance_slack_tokens(v, g):
    """Clearance's Slack service (clearance chart slack.*, docs/clearance-slack.md): the values of the `clearance.slack` block
    for the chart's slack.*, the people-dex client, the route, the link page's egress to the IdP and the DNS-01 issuer. Every
    token is neutral while clearance.slack.enabled is off (and only used under `#@if clearance.slack.enabled`), so a cluster
    that does not ask for it renders byte for byte what it did before; the values are checked when on."""
    k = lambda key, d="": g(f"clearance.slack.{key}", None) if g(f"clearance.slack.{key}", None) is not None else d  # noqa: E731
    out = {"CLEARANCE_SLACK_PUBLIC_URL": '""', "CLEARANCE_SLACK_HOST": "", "CLEARANCE_SLACK_CLIENT_ID": '""',
           "CLEARANCE_SLACK_TRANSPORT": "socket", "CLEARANCE_SLACK_WEB_URL": '""', "CLEARANCE_SLACK_ROUTES": "{}",
           "CLEARANCE_SLACK_IMAGE_DIGEST": "", "CLEARANCE_SLACK_IDP_PEERS": "[]", "CLEARANCE_SLACK_IDP_PORT": "443", "CLEARANCE_SLACK_HOST_ALIASES": "[]",
           "CLEARANCE_SLACK_CA_CONFIGMAP": "",
           "CLEARANCE_SLACK_ACME_EMAIL": "", "CLEARANCE_SLACK_ACME_SERVER": "", "CLEARANCE_SLACK_DNS01_ZONE_ID": "",
           "CLEARANCE_SLACK_DNS01_REGION": "", "CLEARANCE_SLACK_DNS01_ROLE_ARN": ""}
    if g("clearance.slack.enabled", None) is not True:
        return out
    problems = clearance_slack_problems(v)
    if problems:
        raise ApronError(problems[0])
    scheme = g("gateway.scheme", "") or "http"
    _, host = clearance_slack_url(v)
    domain = g("domain")
    web = k("webUrl", "") or (f"{scheme}://clearance.{domain}/changes/{{id}}" if g("clearance.web.enabled", False) else "")
    routes = k("routes", {}) or {}
    norm = {m: {str(n): str(c) for n, c in (routes.get(m) or {}).items()} for m in ("groups", "apps", "scopes")}
    norm.update({m: str(routes.get(m) or "") for m in ("default", "security", "ops")})
    # The link page reaches people-dex at its public issuer URL (discovery and the token endpoint), through the Gateway: the
    # address dex.<domain> has for the pod (idp.hostAlias, a lab with no DNS for it), else the CIDRs idp.cidrs (default
    # anywhere), on the Gateway's port for the scheme.
    alias = k("idp.hostAlias", "")
    peers = [{"ipBlock": {"cidr": str(__import__("ipaddress").ip_network(str(alias)))}}] if alias else \
        [{"ipBlock": {"cidr": str(c)}} for c in (k("idp.cidrs", None) or ["0.0.0.0/0"])]
    out.update({
        "CLEARANCE_SLACK_PUBLIC_URL": json.dumps(f"https://{host}"),
        "CLEARANCE_SLACK_HOST": host,
        "CLEARANCE_SLACK_CLIENT_ID": json.dumps(str(k("slackClientId"))),
        "CLEARANCE_SLACK_TRANSPORT": str(k("transport", "") or "socket"),
        "CLEARANCE_SLACK_WEB_URL": json.dumps(str(web)),
        "CLEARANCE_SLACK_ROUTES": json.dumps(norm),
        "CLEARANCE_SLACK_IMAGE_DIGEST": str(g("versions.clearance.slackImageDigest")),
        "CLEARANCE_SLACK_IDP_PEERS": json.dumps(peers),
        "CLEARANCE_SLACK_IDP_PORT": "443" if scheme == "https" else "80",
        "CLEARANCE_SLACK_HOST_ALIASES": json.dumps([{"ip": str(alias), "hostnames": [f"dex.{domain}"]}] if alias else []),
        # clearance.slack.caConfigMap: the chart's slack.tls.caConfigMap. Only read under `#@if clearance.slack.caConfigMap`.
        "CLEARANCE_SLACK_CA_CONFIGMAP": _client_setting(g, "clearance.slack.caConfigMap", ""),
    })
    if (k("tls.mode", "") or "gateway-existing") == "dns01-route53":
        d = lambda key, df="": g(f"clearance.slack.tls.dns01.{key}", None) or df  # noqa: E731
        out.update({
            "CLEARANCE_SLACK_ACME_EMAIL": str(d("email")),
            "CLEARANCE_SLACK_ACME_SERVER": str(d("server", "https://acme-v02.api.letsencrypt.org/directory")),
            "CLEARANCE_SLACK_DNS01_ZONE_ID": str(d("hostedZoneID")),
            "CLEARANCE_SLACK_DNS01_REGION": str(d("region", "us-east-1")),
            "CLEARANCE_SLACK_DNS01_ROLE_ARN": str(d("roleARN")),
        })
    return out


def _glob_regex(glob):
    """A `<cluster glob>/<env glob>` entry as an anchored regex with no backslashes (it sits in a Go template string):
    `*` is any run of non-`/` characters, every other punctuation mark a one-character class."""
    out = []
    for ch in glob:
        if ch == "*":
            out.append("[^/]*")
        elif ch.isalnum():
            out.append(ch)
        else:
            out.append(f"[{ch}]")
    return "^" + "".join(out) + "$"


def clearance_gate_tokens(g):
    """The Argo CD gate (clearance docs/gate.md, G-ARGO-4/5): the plugin sidecar on argocd-apps' repo-server and the
    tenant-onboarding ApplicationSet's plugin source. Only used under `#@if clearance.gate.enabled`; the values are
    checked when it is on."""
    on = bool(g("clearance.gate.enabled", False))
    envs = list(g("clearance.protectedEnvironments", None) or [])
    if on:  # a cluster that does not turn the gate on is not held to the gate's reading of the key
        for e in envs:
            if str(e).count("/") != 1:
                raise ApronError(f"clearance.protectedEnvironments: {e!r} is '<cluster glob>/<env glob>'")
    regex = "|".join(_glob_regex(str(e)) for e in envs) if envs and on else "^.*$"
    cmp_image, wait_image = g("versions.clearance.cmpImage", "") or "", g("versions.clearance.waitImage", "") or ""
    if on and not (cmp_image and wait_image):
        raise ApronError("clearance.gate.enabled needs versions.clearance.cmpImage and waitImage (the plugin sidecar and "
                         "the PreSync wait images, by digest, from the clearance release that publishes them)")
    prev_wait = g("versions.clearance.previousWaitImage", "") or ""
    if on and prev_wait:
        if prev_wait == wait_image:
            raise ApronError("versions.clearance.previousWaitImage equals waitImage: remove it (it is for the one release after a wait-image change)")
        if not re.fullmatch(r"[^\s'\"]+@sha256:[0-9a-f]{64}", prev_wait):
            raise ApronError("versions.clearance.previousWaitImage is a digest reference (<repo>@sha256:<64 hex>)")
    ns = g("clearance.namespace", None) or "clearance-system"
    alias = g("clearance.gate.hostAlias", "") or ""
    if alias and "=" not in alias:
        raise ApronError("clearance.gate.hostAlias is 'ip=host[,host]'")
    alias_ip, _, alias_hosts = alias.partition("=")
    hosts = [h for h in alias_hosts.split(",") if h]
    apps = [str(a) for a in (g("clearance.gate.apps", None) or [])]
    if on:
        for a in apps:
            if not re.fullmatch(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?", a):
                raise ApronError(f"clearance.gate.apps: {a!r} is not an app name")
    # clearance.gate.canary: a second sidecar (clearance-cmp-canary, plugin `clearance-canary`) from another image, named
    # by the listed apps only (clearance docs/gate.md, "Rolling out a plugin release"). Unset: nothing renders and the
    # plugin name is the literal `clearance`, so the render is what it was.
    canary_image = g("clearance.gate.canary.image", "") or ""
    canary_apps_raw = g("clearance.gate.canary.apps", None) or []
    canary_apps = [str(a) for a in canary_apps_raw] if isinstance(canary_apps_raw, list) else []
    plugin_name = "clearance"
    if on and g("clearance.gate.canary", None):
        if not re.fullmatch(r"[^\s'\"]+@sha256:[0-9a-f]{64}", canary_image):
            raise ApronError("clearance.gate.canary.image is a digest reference (<repo>@sha256:<64 hex>)")
        if not isinstance(canary_apps_raw, list):
            raise ApronError("clearance.gate.canary.apps is a list of app names ([gate-api]), not a string")
        if not canary_apps:
            raise ApronError("clearance.gate.canary.apps lists the apps that use the canary plugin; an image with no app would run an idle sidecar")
        for a in canary_apps:
            if not re.fullmatch(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?", a):
                raise ApronError(f"clearance.gate.canary.apps: {a!r} is not an app name")
        if len(set(canary_apps)) != len(canary_apps):
            raise ApronError("clearance.gate.canary.apps lists an app twice")
        if apps and not set(canary_apps) <= set(apps):
            raise ApronError("clearance.gate.canary.apps names an app clearance.gate.apps leaves out: the gate does not cover it, so it would never use the plugin")
        plugin_name = ('{{ if regexMatch "^(' + "|".join(canary_apps) + ')$" .appName }}clearance-canary{{ else }}clearance{{ end }}')
    elif not on:
        canary_image = ""
    agent_api = g("clearance.gate.agent.apiURL", "") or ""
    gate_url_default = g("clearance.gate.url", "") or f"http://clearance-core.{ns}.svc:8080"
    agent_host = urllib.parse.urlparse(agent_api).hostname or ""
    agent_image = g("versions.clearance.argocdAgentImage", "") or ""
    # The agent's project ceiling and namespaces: clearance.gate.agent.projects / protectedNamespaces, or, with the gate rule
    # (clearance.gate.agent.rule) and either unset, the rule's literal projects / namespaces (apron check holds them against the rule).
    agent_projects, agent_namespaces = gate_agent_ceiling(g)
    if on and g("clearance.gate.agent", None):
        if not (agent_api and agent_projects and agent_namespaces):
            raise ApronError("clearance.gate.agent needs apiURL, projects and protectedNamespaces (or a clearance.gate.agent.rule that names literal projects and namespaces)")
        if "@sha256:" not in agent_image or not g("versions.clearance.argocdAgentChart", ""):
            raise ApronError("clearance.gate.agent needs versions.clearance.argocdAgentImage (by digest) and argocdAgentChart")
    agent_repo, _, agent_digest = agent_image.partition("@")
    agent_chart = g("versions.clearance.argocdAgentChart", "") or ""
    # clearance.gate.tenantPlugin: false keeps the tenant-onboarding ApplicationSet from giving any Application the plugin, so
    # the gate covers only what opts in by annotation (clearance docs/gate.md, "Annotation opt-in"). Unset or true: as before.
    tenant_plugin = g("clearance.gate.tenantPlugin", None)
    if on and tenant_plugin is not None and not isinstance(tenant_plugin, bool):
        raise ApronError("clearance.gate.tenantPlugin is true or false")
    low = g("clearance.gate.lowerZone", None)
    if on and low is not None and not isinstance(low, bool):
        raise ApronError("clearance.gate.lowerZone is true or false")
    # The agent's service account (the policy names it as the only ClearanceGrant writer, and the core's provider entry as a principal): the chart's
    # default, or clearance.gate.agentServiceAccount "<namespace>:<name>", passed to the chart. The Application installs it in clearance-system.
    agent_sa = g("clearance.gate.agentServiceAccount", None)
    agent_sa_name = ""
    if on and agent_sa and g("clearance.gate.agent", None):
        sa_ns, _, agent_sa_name = str(agent_sa).partition(":")
        if sa_ns != "clearance-system" or not re.fullmatch(r"[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?", agent_sa_name):
            raise ApronError("clearance.gate.agentServiceAccount is clearance-system:<name> with gate.agent (the agent runs in clearance-system, as that account)")
    opt_in = g("clearance.gate.agent.optIn", None)
    agent_env = g("clearance.gate.agent.environment", None)
    if on and g("clearance.gate.agent", None):
        if opt_in is not None and not isinstance(opt_in, bool):
            raise ApronError("clearance.gate.agent.optIn is true or false")
        if agent_env is not None and not re.fullmatch(r"[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?", str(agent_env)):
            raise ApronError("clearance.gate.agent.environment is a DNS label (the environment of a protected namespace that carries no clearance.hangar.io/environment label)")
        if opt_in:
            # The opt-in is in the agent chart from clearance 0.49.0 (G-ARGO-10c); an older chart ignores the value and would render an agent that does nothing.
            try:
                chart_v = tuple(int(x) for x in re.fullmatch(r"(\d+)\.(\d+)\.(\d+)", agent_chart).groups())
            except AttributeError:
                chart_v = (0, 0, 0)
            if chart_v < (0, 49, 0):
                raise ApronError("clearance.gate.agent.optIn needs versions.clearance.argocdAgentChart 0.49.0 or later (the annotation opt-in, clearance G-ARGO-10c)")
            # The core must let this cluster's agent report protected pairs (its provider entry's `protection`), or every report is a 403
            # and no Application is ever switched. Checked where the core runs here; a core on another cluster is that cluster's file.
            # The principal is the agent's service account as the core knows a caller on its own cluster: <namespace>/<name>. An entry counts when
            # its glob matches that principal, the cluster after the `=` is this one, and the same entry lists a principal that glob covers.
            cluster = g("name", "")
            principal = (g("clearance.gate.agentServiceAccount", None) or "clearance-system:clearance-argocd-agent").replace(":", "/", 1)

            def _grants_protection(entry):
                for x in (entry.get("protection") or []):
                    glob, _, cl = str(x).rpartition("=")
                    if cl == cluster and fnmatch.fnmatchcase(principal, glob) and any(
                            fnmatch.fnmatchcase(principal, str(q)) for q in (entry.get("principals") or [])):
                        return True
                return False
            if g("components.clearance", False) and not any(_grants_protection(p) for p in (g("clearance.extraProviders", None) or []) if isinstance(p, dict)):
                raise ApronError(f"clearance.gate.agent.optIn needs a clearance.extraProviders entry with protection: [\"{principal}={cluster}\"] "
                                 f"and {principal} among its principals (clearance docs/gate.md, \"Turning it on\"): without it the core refuses the agent's reports")
    # clearance.gate.agent.ownedProject {create: true}: apron renders the agent's own Namespaces and AppProjects
    # (56-clearance-gate/agent/owned.yaml, a second source of the agent's Application), for a rehearsal whose project and namespaces nothing else makes. Off unless create is true.
    owned_ns, owned_proj = "", ""
    owned = g("clearance.gate.agent.ownedProject", None)
    if on and g("clearance.gate.agent", None) and owned is not None:
        if not isinstance(owned, dict):
            raise ApronError("clearance.gate.agent.ownedProject is a map: {create: true, sourceRepos: [...]}")
        for k in owned:
            if k not in ("create", "sourceRepos"):
                raise ApronError(f"clearance.gate.agent.ownedProject.{k} is not a setting (create, sourceRepos)")
        if not isinstance(owned.get("create", False), bool):
            raise ApronError("clearance.gate.agent.ownedProject.create is true or false")
        if owned.get("create"):
            dns = r"[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?"
            projs, nss = agent_projects, agent_namespaces
            for key, vals in (("projects", projs), ("protectedNamespaces", nss)):
                if not isinstance(vals, list) or not all(isinstance(x, str) and re.fullmatch(dns, x) for x in vals):
                    raise ApronError(f"clearance.gate.agent.ownedProject.create needs clearance.gate.agent.{key} to be a list of DNS labels")
            if "default" in projs:
                raise ApronError("clearance.gate.agent.ownedProject.create would own the AppProject 'default': name the agent's own projects")
            repos = owned.get("sourceRepos", None)
            if repos is None:
                repos = [g("repoURL", "")]
            if not isinstance(repos, list) or not repos or not all(isinstance(x, str) and x for x in repos):
                raise ApronError("clearance.gate.agent.ownedProject.sourceRepos is a non-empty list of repository URLs (unset: this cluster's gitops repository)")
            labels = "  labels:\n    hangar.io/component: cluster-config\n    hangar.io/subcomponent: policy\n"
            # Prune=false,Delete=false: Argo CD never deletes these on a prune or when the Application goes (the agent labels the
            # namespaces; a deleted namespace is the outage this was added for). Wave -1: the namespace before anything in it.
            owned_ns = "---\n".join(
                f"apiVersion: v1\nkind: Namespace\nmetadata:\n  name: {json.dumps(n)}\n{labels}"
                f"  annotations:\n    argocd.argoproj.io/sync-wave: \"-1\"\n    argocd.argoproj.io/sync-options: Prune=false,Delete=false\n" for n in nss)
            dests = "".join(f"    - {{server: https://kubernetes.default.svc, namespace: {json.dumps(n)}}}\n" for n in nss)
            srcs = "".join(f"    - {json.dumps(r)}\n" for r in repos)
            owned_proj = "---\n".join(
                f"apiVersion: argoproj.io/v1alpha1\nkind: AppProject\nmetadata:\n  name: {json.dumps(pr)}\n  namespace: argocd-apps\n{labels}"
                f"  annotations:\n    argocd.argoproj.io/sync-wave: \"0\"\n    argocd.argoproj.io/sync-options: Prune=false,Delete=false\n"
                f"spec:\n  description: \"The Clearance agent's own project; it may deploy only into the agent's protected namespaces\"\n"
                f"  sourceRepos:\n{srcs}  destinations:\n{dests}" for pr in projs)
    return {
        "CLEARANCE_AGENT_OWNED_NAMESPACES": owned_ns,
        "CLEARANCE_AGENT_OWNED_PROJECTS": owned_proj,
        "CLEARANCE_GATE_ENV_REGEX": regex,
        # gate.apps limits the plugin to those apps, so a cluster can turn the gate on one app at a time. Empty: every
        # app in a protected environment. No backslash: the regex sits in a Go-template double-quoted string.
        # tenantPlugin: false matches no app (an app name is never empty), so no tenant Application is given the plugin.
        "CLEARANCE_GATE_APP_REGEX": ("^$" if (on and tenant_plugin is False) else (f"^({'|'.join(apps)})$" if apps else "^.*$")),
        "CLEARANCE_AGENT_ENVIRONMENT": str(agent_env or ""),
        "CLEARANCE_AGENT_SERVICE_ACCOUNT": agent_sa_name,
        "CLEARANCE_GATE_HOST_ALIASES": json.dumps([{"ip": alias_ip, "hostnames": hosts}] if alias else []),
        "CLEARANCE_AGENT_CHART_VERSION": agent_chart,
        "CLEARANCE_AGENT_IMAGE_REPOSITORY": agent_repo,
        # The chart builds <repository>:<tag>, so the digest pin goes in the tag.
        "CLEARANCE_AGENT_IMAGE_TAG": f"v{agent_chart}@{agent_digest}" if agent_digest else "",
        "CLEARANCE_AGENT_API_URL": agent_api,
        # clearance.gate.agent.coreURL: the agent's own core URL (agent chart coreURL), apart from clearance.gate.url, which the plugin,
        # the wait Job and the admission policy's pin keep. Unset: clearance.gate.url, as before.
        "CLEARANCE_AGENT_CORE_URL": _client_setting(g, "clearance.gate.agent.coreURL", gate_url_default)
        if on and g("clearance.gate.agent", None) else gate_url_default,
        "CLEARANCE_AGENT_PROJECTS": json.dumps(agent_projects),
        "CLEARANCE_AGENT_PROTECTED_NAMESPACES": json.dumps(agent_namespaces),
        # clearance.gate.agent.rule (W-42; agent chart 0.56.0 gateRule) verbatim, and ruleOptions (gateRuleOptions, only the keys
        # set), each a JSON flow mapping. Only under their #@if lines; apron check validates both.
        "CLEARANCE_AGENT_GATE_RULE": json.dumps(gate_rule(g) or {}),
        "CLEARANCE_AGENT_GATE_RULE_OPTIONS": json.dumps(g("clearance.gate.agent.ruleOptions", None) or {}),
        "CLEARANCE_AGENT_HOST_ALIASES": json.dumps([{"ip": alias_ip, "hostnames": hosts + ([agent_host] if agent_host and agent_host not in hosts else [])}]
                                                   if alias else []),
        # clearance.gate.agent.grantExpiry (I-44; agent chart 0.55.0 grantExpiry): the chart's values as one flow mapping. mode audit (the
        # default) or enforce is the chart's enforce; argocdUser is the controller the admission policy names, so the webhook matches the
        # same writer. Only under `#@if clearance.gate.agent.grantExpiry`; check.py validates the block.
        "CLEARANCE_AGENT_GRANT_EXPIRY": json.dumps(_agent_grant_expiry(g)),
        # clearance.gate.agent.statusHeartbeat: the chart's statusHeartbeat (one unit: 90s, 5m, 1h). Only under its #@if.
        "CLEARANCE_AGENT_STATUS_HEARTBEAT": str(g("clearance.gate.agent.statusHeartbeat", "") or ""),
        # clearance.gate.previousURL as the agent chart's waitJob.previousURL: read by the chart's admission exemption (SEC-8) and by the
        # grant-expiry webhook. Only under `#@if clearance.gate.previousURL`.
        "CLEARANCE_GATE_PREVIOUS_URL": str(g("clearance.gate.previousURL", "") or ""),
        # How the plugin and the wait Job reach the core: in-cluster on the control plane, else a gateway route.
        "CLEARANCE_GATE_URL": g("clearance.gate.url", "") or f"http://clearance-core.{ns}.svc:8080",
        "CLEARANCE_GATE_HOST_ALIAS": alias,
        "CLEARANCE_CMP_IMAGE": cmp_image,
        "CLEARANCE_CMP_CANARY_IMAGE": canary_image,
        "CLEARANCE_PLUGIN_NAME": plugin_name,
        "CLEARANCE_WAIT_IMAGE": wait_image,
    }


def _agent_grant_expiry(g):
    """clearance.gate.agent.grantExpiry -> the agent chart's grantExpiry values. Keys that are unset stay out (the chart's
    defaults apply), so the rendered mapping names only what cluster.yaml set, plus argocdUser whenever the webhook is on."""
    ge = g("clearance.gate.agent.grantExpiry", None)
    if not isinstance(ge, dict):
        return {}
    out = {}
    if ge.get("enabled") is not None:
        out["enabled"] = ge.get("enabled") is True
    if ge.get("mode") is not None:
        out["enforce"] = ge.get("mode") == "enforce"
    if ge.get("acceptResidualRisk") is not None:
        out["acceptResidualRisk"] = ge.get("acceptResidualRisk") is True
    if out.get("enabled"):
        out["argocdUser"] = "system:serviceaccount:" + (g("clearance.gate.argocdServiceAccount", None) or "argocd-apps:argocd-application-controller")
    return out


def _host_alias(g, key):
    """`ip=host[,host]` -> (ip, [hosts]); ("", []) when unset."""
    alias = g(key, "") or ""
    if not alias:
        return "", []
    ip, sep, hosts = alias.partition("=")
    hs = [h for h in hosts.split(",") if h]
    if not sep or not ip or not hs:
        raise ApronError(f"{key} is 'ip=host[,host]'")
    return ip, hs


def clearance_ledger_tokens(g):
    """The evidence ledger on the cluster that runs the Clearance core (clearance C-3, docs/core.md "The evidence
    ledger"): the chart's ledger.* values. Every token is empty/neutral while clearance.ledger.enabled is off, so a
    cluster that does not ask for it renders byte-for-byte what it did before."""
    on = bool(g("clearance.ledger.enabled", False))
    out = {"CLEARANCE_LEDGER_WITNESS_POLICY": '""', "CLEARANCE_LEDGER_RETIRED_KEYS": '""',
           "CLEARANCE_LEDGER_KEY_SECRET": "", "CLEARANCE_LEDGER_EGRESS": "[]", "CLEARANCE_LEDGER_HOST_ALIASES": "[]", "CLEARANCE_LEDGER_HOST_ALIASES_MORE": "", "CLEARANCE_LEDGER_TOWER_HOSTNAMES_MORE": "",
           "CLEARANCE_LEDGER_CHECKPOINT_INTERVAL": "", "CLEARANCE_LEDGER_STALL_AFTER": "", "CLEARANCE_LEDGER_TIER3_WAIT": "true",
           "CLEARANCE_LEDGER_STORAGE_SIZE": "", "CLEARANCE_LEDGER_STORAGE_CLASS": ""}
    if not on:
        return out
    witnesses = g("clearance.ledger.witnesses", None) or []
    lines, names, ports = [], [], set()
    for w in witnesses:
        wname, vkey, url = (str(w.get(k, "")) for k in ("name", "vkey", "url")) if isinstance(w, dict) else ("", "", "")
        if not (re.fullmatch(r"[a-z0-9][-a-z0-9_]*", wname) and vkey and url):
            raise ApronError("clearance.ledger.witnesses: each witness is {name, vkey, url}")
        if wname in names:
            raise ApronError(f"clearance.ledger.witnesses: {wname!r} is listed twice")
        u = urllib.parse.urlparse(url)
        if u.scheme not in ("http", "https") or not u.hostname or u.path not in ("", "/") or u.query:
            raise ApronError(f"clearance.ledger.witnesses: {wname}: url is http(s)://host[:port], the witness's base "
                             "(the log appends /add-checkpoint)")
        _, ktype = parse_vkey(vkey)
        if ktype != 0x04:
            raise ApronError(f"clearance.ledger.witnesses: {wname}: vkey is not a witness cosignature key (type 0x04): "
                             "list the key `clearance ledger keygen --witness` prints")
        names.append(wname)
        lines.append(f"witness {wname} {vkey} {url.rstrip('/')}")
        ports.add(u.port or (443 if u.scheme == "https" else 80))
    quorum = str(g("clearance.ledger.quorum", "all") or "all")
    if len(names) == 1:
        lines.append(f"quorum {names[0]}")
    elif names:
        if not re.fullmatch(r"all|any|[1-9][0-9]*", quorum) or (quorum.isdigit() and int(quorum) > len(names)):
            raise ApronError("clearance.ledger.quorum is all, any or a number of the listed witnesses")
        lines += [f"group witnesses {quorum} {' '.join(names)}", "quorum witnesses"]
    out["CLEARANCE_LEDGER_KEY_SECRET"] = str(g("clearance.ledger.keySecret", "") or f"hangar-ledger-{g('name')}-key")
    out["CLEARANCE_LEDGER_WITNESS_POLICY"] = json.dumps("\n".join(lines) + "\n")
    retired = [str(k) for k in (g("clearance.ledger.retiredKeys", None) or [])]
    for k in retired:
        parse_vkey(k)
    out["CLEARANCE_LEDGER_RETIRED_KEYS"] = json.dumps("\n".join(retired) + "\n" if retired else "")
    # Egress to the witnesses only: their port(s), and the host alias's address when the core reaches them by one.
    ip, hosts = _host_alias(g, "clearance.ledger.hostAlias")
    peer = [{"to": [{"ipBlock": {"cidr": f"{ip}/32"}}]}] if ip else [{}]
    out["CLEARANCE_LEDGER_EGRESS"] = json.dumps([{**peer[0], "ports": [{"protocol": "TCP", "port": p} for p in sorted(ports)]}])
    if ip:
        out["CLEARANCE_LEDGER_HOST_ALIASES"] = json.dumps([{"ip": ip, "hostnames": hosts}])
        # Kubernetes merges hostAliases by ip, so a second entry for Tower's address would replace the first: join its hostnames.
        if ip == g("tower.hostAliasIP", ""):
            out["CLEARANCE_LEDGER_TOWER_HOSTNAMES_MORE"] = "".join(", " + json.dumps(h) for h in hosts)
        else:
            out["CLEARANCE_LEDGER_HOST_ALIASES_MORE"] = ", " + json.dumps({"ip": ip, "hostnames": hosts})
    for key, tok, pat in (("checkpointInterval", "CHECKPOINT_INTERVAL", r"[0-9]+(ns|us|ms|s|m|h)([0-9]+(ns|us|ms|s|m|h))*"),
                          ("stallAfter", "STALL_AFTER", r"[0-9]+(ns|us|ms|s|m|h)([0-9]+(ns|us|ms|s|m|h))*")):
        val = str(g(f"clearance.ledger.{key}", "") or "")
        if val and not re.fullmatch(pat, val):
            raise ApronError(f"clearance.ledger.{key} is a Go duration (e.g. 1m)")
        out[f"CLEARANCE_LEDGER_{tok}"] = val
    out["CLEARANCE_LEDGER_TIER3_WAIT"] = "false" if g("clearance.ledger.tier3Wait", True) is False else "true"
    out["CLEARANCE_LEDGER_STORAGE_SIZE"] = str(g("clearance.ledger.storage.size", "") or "1Gi")
    out["CLEARANCE_LEDGER_STORAGE_CLASS"] = str(g("clearance.ledger.storage.storageClass", "") or "")
    return out


def clearance_observe_tokens(v, g):
    """Clearance's Kubernetes audit collector (clearance charts/clearance-observe-k8s). The API server's flags and the TLS
    Secret are hack/observe-audit.sh's. Only used where clearance.observe.enabled; the values are checked when it is on."""
    on = bool(g("clearance.observe.enabled", False))
    image, chart = g("versions.clearance.observeK8sImage", "") or "", g("versions.clearance.observeK8sChart", "") or ""
    namespaces = [str(n) for n in (g("clearance.observe.protectedNamespaces", None) or [])]
    kubelet_nodes = [str(n) for n in (g("clearance.observe.kubeletNodes", None) or [])]
    service_ip = str(g("clearance.observe.serviceIP", "") or "")
    if on:
        if "@sha256:" not in image or not chart:
            raise ApronError("clearance.observe.enabled needs versions.clearance.observeK8sImage (by digest) and observeK8sChart")
        if not namespaces:
            raise ApronError("clearance.observe.protectedNamespaces is required: the namespaces the collector watches")
        try:
            ipaddress.ip_address(service_ip)
        except ValueError:
            raise ApronError("clearance.observe.serviceIP is required: the collector's pinned ClusterIP, the one its "
                             "certificate names (hack/observe-audit.sh prepare --service-ip)") from None
    repo, _, digest = image.partition("@")
    gate_url_default = g("clearance.gate.url", "") or f"http://clearance-core.{targets_namespace(g)}.svc:8080"
    # The instance that syncs tenant apps: the same choice as XR_APP_NAMESPACE.
    argocd_ns = str(g("clearance.observe.argocdNamespace", "") or ("argocd" if v["isControlPlane"] else "argocd-apps"))
    # The platform instance (G-ARGO-10a): where a second instance syncs this repository, its application controller's writes
    # are GitOps, attributed to the Application they carry. On the control plane one instance does both, so there is none to name
    # (the chart refuses a platform subject that is also the gated one).
    platform_ns = str(g("clearance.observe.platformGitopsNamespace", "") or ("" if v["isControlPlane"] else "argocd"))
    if platform_ns == argocd_ns:
        platform_ns = ""
    platform_subjects = [f"system:serviceaccount:{platform_ns}:argocd-application-controller"] if platform_ns else []
    return {
        "CLEARANCE_OBSERVE_CHART_VERSION": chart,
        # clearance.observe.coreURL: the collector's own core URL (chart coreURL), apart from clearance.gate.url. Unset: clearance.gate.url.
        "CLEARANCE_OBSERVE_CORE_URL": _client_setting(g, "clearance.observe.coreURL", gate_url_default) if on else gate_url_default,
        # clearance.observe.caConfigMap: the chart's tls.caConfigMap. Only read under `#@if clearance.observe.caConfigMap`.
        "CLEARANCE_OBSERVE_CA_CONFIGMAP": _client_setting(g, "clearance.observe.caConfigMap", "") if on else "",
        "CLEARANCE_OBSERVE_IMAGE_REPOSITORY": repo,
        # The chart builds <repository>:<tag>, so the digest pin goes in the tag.
        "CLEARANCE_OBSERVE_IMAGE_TAG": f"v{chart}@{digest}" if digest else "",
        "CLEARANCE_OBSERVE_PROTECTED_NAMESPACES": json.dumps(namespaces),
        "CLEARANCE_OBSERVE_KUBELET_NODES": json.dumps(kubelet_nodes),
        "CLEARANCE_OBSERVE_ARGOCD_NAMESPACE": argocd_ns,
        # Both Argo CD instances name this service account the same; only the namespace differs.
        "CLEARANCE_OBSERVE_ARGO_SUBJECT": f"system:serviceaccount:{argocd_ns}:argocd-application-controller",
        # The same controller as <namespace>/<name>: the chart's argocd.applicationControllerServiceAccount (OS-10). Only read under
        # `#@if _observeOwnDefaults`.
        "CLEARANCE_OBSERVE_ARGO_SA": f"{argocd_ns}/argocd-application-controller",
        # The namespaces the chart governs (its own list: protectedNamespaces, the Argo CD namespace, then rules.extraGovernedNamespaces,
        # which the template sets to [kube-system]; unique), quoted, for the calico-cni-pod-status noise rule Apron now carries
        # itself (OS-10). Only read under `#@if _observeOwnDefaults`.
        "CLEARANCE_OBSERVE_GOVERNED_NAMESPACES": json.dumps(list(dict.fromkeys(list(namespaces) + [argocd_ns, "kube-system"]))),
        "CLEARANCE_OBSERVE_SERVICE_IP": service_ip,
        "CLEARANCE_OBSERVE_PLATFORM_GITOPS_SUBJECTS": json.dumps(platform_subjects),
        "CLEARANCE_OBSERVE_PLATFORM_GITOPS_NAMESPACES": json.dumps([platform_ns] if platform_ns else []),
    }


def clearance_observe_aws_tokens(g):
    """Clearance's AWS collector (clearance charts/clearance-observe-aws), installed into clearance-system so its service
    account is the one the AWS roles trust. Only used where clearance.observeAWS.enabled; the values are checked when on.
    Registering the collector as provider observe-aws and as an auditor is cluster.yaml's (extraProviders, extraAuditors)."""
    k = lambda key, d="": g(f"clearance.observeAWS.{key}", None) if g(f"clearance.observeAWS.{key}", None) is not None else d  # noqa: E731
    on = bool(k("enabled", False))
    image, chart = g("versions.clearance.observeAWSImage", "") or "", g("versions.clearance.observeAWSChart", "") or ""
    account, queue, role = str(k("account") or ""), str(k("queueURL") or ""), str(k("roleARN") or "")
    apply_roles = [str(r) for r in (k("applyRoles", []) or [])]
    if on:
        if "@sha256:" not in image or not chart:
            raise ApronError("clearance.observeAWS.enabled needs versions.clearance.observeAWSImage (by digest) and observeAWSChart")
        for key, val in (("account", account), ("queueURL", queue), ("roleARN", role)):
            if not val:
                raise ApronError(f"clearance.observeAWS.{key} is required")
        if not apply_roles:
            raise ApronError("clearance.observeAWS.applyRoles is required: the role names that apply changes, which the collector matches")
    region = str(k("region", "") or "us-east-1")
    repo, _, digest = image.partition("@")
    gate_url_default = g("clearance.gate.url", "") or f"http://clearance-core.{targets_namespace(g)}.svc:8080"
    api_url_default = f"http://clearance-api.{targets_namespace(g)}.svc:8080"
    jl = lambda key, d=(): json.dumps([str(x) for x in (k(key, list(d)) or [])])  # noqa: E731
    return {
        "CLEARANCE_OBSERVE_AWS_CHART_VERSION": chart,
        # clearance.observeAWS.apiURL / coreURL: the collector's own URLs (chart apiURL, coreURL). Unset: the in-cluster http
        # clearance-api and clearance.gate.url, as before.
        "CLEARANCE_OBSERVE_AWS_API_URL": (_client_setting(g, "clearance.observeAWS.apiURL", api_url_default) if on else api_url_default),
        "CLEARANCE_OBSERVE_AWS_CORE_URL": (_client_setting(g, "clearance.observeAWS.coreURL", gate_url_default) if on else gate_url_default),
        # clearance.observeAWS.caConfigMap: the chart's tls.caConfigMap. Only read under `#@if clearance.observeAWS.caConfigMap`.
        "CLEARANCE_OBSERVE_AWS_CA_CONFIGMAP": (_client_setting(g, "clearance.observeAWS.caConfigMap", "") if on else ""),
        "CLEARANCE_OBSERVE_AWS_IMAGE_REPOSITORY": repo,
        "CLEARANCE_OBSERVE_AWS_IMAGE_TAG": f"v{chart}@{digest}" if digest else "",
        "CLEARANCE_OBSERVE_AWS_ACCOUNT": json.dumps(account),
        "CLEARANCE_OBSERVE_AWS_REGION": json.dumps(region),
        "CLEARANCE_OBSERVE_AWS_QUEUE_URL": json.dumps(queue),
        "CLEARANCE_OBSERVE_AWS_ENVIRONMENT": json.dumps(str(k("environment") or "")),
        "CLEARANCE_OBSERVE_AWS_ROLE_ARN": json.dumps(role),
        "CLEARANCE_OBSERVE_AWS_TRAIL_ROLE_ARN": json.dumps(str(k("trailRoleARN") or "")),
        "CLEARANCE_OBSERVE_AWS_TRAIL_NAME": json.dumps(str(g("clearance.observeAWS.trail.name", None) or "organization")),
        "CLEARANCE_OBSERVE_AWS_TRAIL_BUCKET": json.dumps(str(g("clearance.observeAWS.trail.bucket", None) or "")),
        "CLEARANCE_OBSERVE_AWS_TRAIL_PREFIX": json.dumps(str(g("clearance.observeAWS.trail.prefix", None) or "")),
        "CLEARANCE_OBSERVE_AWS_TRAIL_REGION": json.dumps(str(g("clearance.observeAWS.trail.region", None) or "us-east-1")),
        "CLEARANCE_OBSERVE_AWS_TRAIL_REGIONS": json.dumps([str(x) for x in (g("clearance.observeAWS.trail.regions", None) or ["us-east-1"])]),
        "CLEARANCE_OBSERVE_AWS_DATA_BUCKETS": jl("dataBuckets"),
        "CLEARANCE_OBSERVE_AWS_RULES": jl("rules", ("observe-aws-cloudtrail", "observe-aws-config")),
        "CLEARANCE_OBSERVE_AWS_APPLY_ROLES": json.dumps(apply_roles),
        "CLEARANCE_OBSERVE_AWS_SSO_ADMIN_ROLES": jl("ssoAdminRoles"),
        "CLEARANCE_OBSERVE_AWS_GOVERNED_ACCOUNTS": jl("governedAccounts"),
    }


TARGET_KINDS = ("k8s-namespace", "k8s-cluster", "aws-account", "github-environment", "other")
TARGET_ID = re.compile(r"^[a-z0-9][a-z0-9._:/-]{0,126}$")
TARGET_TIER = re.compile(r"^[a-z0-9][a-z0-9._-]{0,31}$")
TARGET_SOURCE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,62}$")
# An application namespace is app-<app>-<env> (Glidepath, airframe): the environment is the last word.
# The -cicd service accounts the Glidepath clearance-gate check may register changes as (W-8 pipeline-trust T4: the old shared
# runner and the new clearance-gate account). Each is a gate instance on the Map; drop "pipeline-runner" at W-8 step 7.
GLIDEPATH_GATE_ACCOUNTS = ("pipeline-runner", "clearance-gate")
APP_NAMESPACE = re.compile(r"^app-(?P<app>[a-z0-9][a-z0-9-]*)-(?P<env>[a-z0-9]+)$")


def targets_namespace(g):
    return str(g("clearance.namespace", None) or "clearance-system")


def targets_publishers(g):
    """Who publishes target sets to the core this cluster runs (docs/clearance-map.md): this cluster's own publisher (when
    clearance.targets.enabled and the core is here) and the remote clusters listed in clearance.targets.publishers. Each is
    {cluster, namespace, remote}; the core registers one provider per cluster, with the right to publish that source only."""
    if not g("components.clearance", False):
        return []
    out = []
    if g("clearance.targets.enabled", False):
        out.append({"cluster": g("name"), "namespace": targets_namespace(g), "remote": False})
    for p in g("clearance.targets.publishers", None) or []:
        out.append({"cluster": str(p.get("cluster", "")), "namespace": str(p.get("namespace") or "clearance-system"), "remote": True})
    return out


def validate_target(t, where):
    """The core's strict validation (clearance internal/targets), offline: a bad declaration stops the render, not the publish."""
    if not TARGET_ID.match(t.get("id", "")):
        raise ApronError(f"{where}: id {t.get('id')!r} is a lower-case name of at most 127 characters")
    if t.get("kind") not in TARGET_KINDS:
        raise ApronError(f"{where}: kind is one of {TARGET_KINDS}")
    for f in ("name", "group"):
        if not t.get(f):
            raise ApronError(f"{where}: {f} is required")
    if t.get("registry") and not TARGET_TIER.match(t["registry"]):
        raise ApronError(f"{where}: registry is a lower-case tier name")
    for gt in t["gates"]:
        if not (gt.get("type") and gt.get("instance")) or gt.get("mode") not in ("enforce", "flag"):
            raise ApronError(f"{where}: a gate is {{type, instance, mode: enforce|flag}}")
    for ob in t["observers"]:
        if not (ob.get("provider") and ob.get("source")):
            raise ApronError(f"{where}: an observer is {{provider, source}}")


def clearance_targets_tokens(v, g):
    """The target registry's publisher (templates/59-clearance-targets, docs/clearance-map.md): the targets this cluster
    declares for the Clearance Map, derived from what the renderer already knows. A namespace Clearance protects (the audit
    collector's, the Argo CD gate agent's) is a k8s-namespace target; an application namespace (app-<app>-<env>) names its
    app and environment, which attributes the deployment gate's records to it. The AWS account the collector watches is an
    aws-account target. Gates and observers are the ones this render wires; the scope is the cluster name (the audit
    collector's) or the account (the AWS collector's). clearance.targets.extra adds hand-declared targets."""
    out = {"CLEARANCE_TARGETS_SOURCE": "", "CLEARANCE_TARGETS_JSON": "", "CLEARANCE_TARGETS_SCHEDULE": "",
           "CLEARANCE_TARGETS_EGRESS": "[]", "CLEARANCE_TARGETS_URL": ""}
    if not g("clearance.targets.enabled", False):
        return out
    cluster = g("name")
    core_here = bool(g("components.clearance", False))
    gate_on = bool(g("clearance.gate.enabled", False))
    ns_of_core = targets_namespace(g)
    url = g("clearance.gate.url", "") or f"http://clearance-core.{ns_of_core}.svc:8080"
    if not TARGET_SOURCE.match(cluster):
        raise ApronError(f"clearance.targets: the cluster name {cluster!r} is not a source name")
    schedule = str(g("clearance.targets.schedule", "") or "3-59/15 * * * *")
    if len(schedule.split()) != 5:
        raise ApronError("clearance.targets.schedule is a five-field cron expression")
    tier = "flight" if (g("zone", "") == "upper" and g("registries.flight.namespace", "")) else "ground"
    tier = str(g("clearance.targets.registry", "") or tier)
    default_owner = str(g("clearance.targets.owner", "") or g("clearance.gateOwnerFallback", "") or "group:default/admins")
    owners = {str(k): str(x) for k, x in (g("clearance.targets.owners", None) or {}).items()}
    argo_instance = str(g("clearance.targets.argoInstance", "") or "argocd-agent")
    protected = [str(e) for e in (g("clearance.protectedEnvironments", None) or [])]
    observe_ns = [str(n) for n in (g("clearance.observe.protectedNamespaces", None) or [])] if g("clearance.observe.enabled", False) else []
    agent_ns = [str(n) for n in gate_agent_ceiling(g)[1]] if gate_on and g("clearance.gate.agent", None) else []
    gate_apps = [str(a) for a in (g("clearance.gate.apps", None) or [])]
    targets = []
    for ns in sorted(set(observe_ns) | set(agent_ns)):
        m = APP_NAMESPACE.match(ns)
        app, env = (m.group("app"), m.group("env")) if m else ("", "")
        gates = []
        if app:
            # The Glidepath clearance-gate check registers the change as a service account of the app's -cicd namespace (the
            # core's CLEARANCE_VERIFIERS entries app-*-cicd/pipeline-runner and, from W-8, app-*-cicd/clearance-gate): that principal is what the record's change names
            # (registered_by), so it is the gate's instance. It refuses (enforce) where the environment is protected; elsewhere
            # a change clears at tier 0 and is recorded (flag).
            # An empty clearance.protectedEnvironments protects EVERY environment (the core fails closed), so unset is enforce.
            prot = any(fnmatch.fnmatchcase(f"{cluster}/{env}", e) for e in protected) if protected else True
            # W-8 step 1 (additive): during the split-runner overlap the check may run as either account, so declare both
            # principals (GLIDEPATH_GATE_ACCOUNTS) so neither is undeclared. Until an app has moved, its unused instance
            # shows as silent (info only, clearance internal/api/map.go:705). Step 7 drops pipeline-runner.
            for sa in GLIDEPATH_GATE_ACCOUNTS:
                gates.append({"type": "glidepath", "instance": f"app-{app}-cicd/{sa}", "mode": "enforce" if prot else "flag"})
            if gate_on and (ns in agent_ns if agent_ns else (not gate_apps or app in gate_apps)):
                # The Argo CD gate's agent reports every sync outcome and refused write as provider argocd-agent.
                gates.append({"type": "g-argo", "instance": argo_instance, "mode": "enforce" if g("clearance.gate.enforce", False) else "flag"})
        t = {"id": f"{cluster}.{ns}", "name": ns, "kind": "k8s-namespace", "group": cluster, "registry": tier,
             "scope": cluster, "gates": gates,
             "observers": [{"provider": "observe-k8s", "source": "k8s-audit-webhook"}] if ns in observe_ns else []}
        if app:
            t.update({"env": env, "app": app, "owner": owners.get(app, default_owner)})
        targets.append(t)
    if g("clearance.observeAWS.enabled", False):
        account = str(g("clearance.observeAWS.account", "") or "")
        aenv = str(g("clearance.observeAWS.environment", "") or "")
        agates = [{"type": str(x.get("type", "")), "instance": str(x.get("instance", "")), "mode": str(x.get("mode", ""))}
                  for x in (g("clearance.observeAWS.gates", None) or [])]
        t = {"id": f"aws.{account}", "name": f"aws-{aenv}" if aenv else f"aws-{account}", "kind": "aws-account", "group": account,
             "scope": account, "owner": default_owner, "gates": agates,
             "observers": [{"provider": "observe-aws", "source": "observe-aws"}]}
        if aenv:
            t["env"] = aenv
        targets.append(t)
    for i, x in enumerate(g("clearance.targets.extra", None) or []):
        t = {"gates": [], "observers": [], **{k: x[k] for k in x}}
        validate_target(t, f"clearance.targets.extra[{i}]")
        targets.append(t)
    seen = set()
    for t in targets:
        validate_target(t, f"target {t['id']}")
        if t["id"] in seen:
            raise ApronError(f"clearance.targets: target id {t['id']} is declared twice")
        seen.add(t["id"])
        for k in [k for k, x in t.items() if x in ("", None)]:
            del t[k]
    targets.sort(key=lambda t: t["id"])
    doc = json.dumps({"targets": targets}, indent=2, sort_keys=True)
    egress = []
    # The in-cluster core: clearance.gate.url unset, or naming this cluster's own core Service (clearance-core[.<ns>[.svc[.cluster.local]]]),
    # http on 8080 or https on 8443 (clearance.tls.enabled, with clearance.gate.caConfigMap): the egress is the core's pod and the URL's port.
    parsed = urllib.parse.urlparse(url)
    host = (parsed.hostname or "").rstrip(".")
    # A clearance.gate.hostAlias overrides the name (the core is elsewhere, reached by that address): then the pinned rule applies.
    own_core = bool(g("clearance.gate.url", "")) and not _host_alias(g, "clearance.gate.hostAlias")[0] and host in (
        "clearance-core", f"clearance-core.{ns_of_core}", f"clearance-core.{ns_of_core}.svc", f"clearance-core.{ns_of_core}.svc.cluster.local")
    if core_here and (not g("clearance.gate.url", "") or own_core):
        egress = [{"to": [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": ns_of_core}},
                           "podSelector": {"matchLabels": {"app.kubernetes.io/name": "clearance-core"}}}],
                   "ports": [{"protocol": "TCP", "port": (parsed.port or (443 if parsed.scheme == "https" else 80)) if own_core else 8080}]}]
    else:
        port = parsed.port or (443 if parsed.scheme == "https" else 80)
        ip, _hosts = _host_alias(g, "clearance.gate.hostAlias")
        if not ip:
            # An egress rule with no `to` allows every destination on that port: never render one.
            raise ApronError("clearance.targets.enabled with a core on another cluster needs clearance.gate.hostAlias "
                             "('ip=host'): the publisher's egress is pinned to that address, and an unpinned rule would allow the port to anywhere")
        egress = [{"to": [{"ipBlock": {"cidr": f"{ip}/32"}}], "ports": [{"protocol": "TCP", "port": port}]}]
    out.update({"CLEARANCE_TARGETS_SOURCE": cluster, "CLEARANCE_TARGETS_SCHEDULE": schedule, "CLEARANCE_TARGETS_URL": url,
                "CLEARANCE_TARGETS_EGRESS": json.dumps(egress),
                "CLEARANCE_TARGETS_JSON": "\n".join("    " + line for line in doc.split("\n"))})
    return out


def clearance_attest_tokens(v, g):
    """What clearance-api verifies stored attestations with (api.attest.*, clearance docs/clearance-api.md): public material
    only. The core signs keyless (clearance.attestation.keyless), so the trust is the cluster's trusted root, signing-pki/
    trusted-root.json, and the identity and issuer the certificate names: the core's service account and this cluster's
    issuer. The ConfigMap clearance-attest-trust holds the root (55-clearance/clearance-config/attest-trust.yaml)."""
    on = bool(g("clearance.attestation.keyless", False)) and bool(g("signing.trustedRoot", False)) and bool(g("components.clearance", False))
    ns = targets_namespace(g)
    # clearance-api refuses a plain-http Rekor URL unless it is loopback or an in-cluster Service name (it is a link people
    # follow), so the public Gateway host is offered only where the Gateway serves https; an http lab shows the index as text.
    public_rekor = (f"https://rekor.{g('domain')}" if g("components.glidepath", False) and g("components.gatewayRoutes", False)
                    and str(g("gateway.scheme", "") or "http") == "https" else "")
    return {
        "CLEARANCE_ATTEST_TRUST_ROOT_JSON": signing_file(v, "trusted-root.json") if on else '""',
        "CLEARANCE_ATTEST_IDENTITY": f"https://kubernetes.io/namespaces/{ns}/serviceaccounts/clearance-core",
        "CLEARANCE_ATTEST_ISSUER": str(g("clearance.attestation.issuer", "") or g("issuer")),
        "CLEARANCE_ATTEST_REKOR_PUBLIC_URL": str(g("clearance.attestation.rekorPublicUrl", "") or public_rekor),
    }


def clearance_witness_tokens(g):
    """The ledger's witness on a protected cluster (clearance charts/clearance-witness, installed from the published chart as an
    Argo CD Application in templates/56-clearance-witness, at versions.clearance.chart, with the image pinned by digest).
    Empty while it is off."""
    on = bool(g("clearance.witness.enabled", False))
    image = g("versions.clearance.witnessImage", "") or ""
    domain = g("domain", "") or ""
    out = {"CLEARANCE_WITNESS_NAME": "", "CLEARANCE_WITNESS_KEY_SECRET": "", "CLEARANCE_WITNESS_IMAGE_REPOSITORY": "", "CLEARANCE_WITNESS_IMAGE_DIGEST": "", "CLEARANCE_WITNESS_HOST": "", "CLEARANCE_WITNESS_LOGS": '""',
           "CLEARANCE_WITNESS_STORAGE_SIZE": "", "CLEARANCE_WITNESS_STORAGE_CLASS": ""}
    if not on:
        return out
    if "@sha256:" not in image:
        raise ApronError("clearance.witness.enabled needs versions.clearance.witnessImage, by digest (the clearance-witness "
                         "image from the clearance release that publishes it)")
    chart = str(g("versions.clearance.chart", "") or "")
    try:
        too_old = tuple(int(x) for x in chart.lstrip("v").split(".")[:2]) < (0, 65)
    except ValueError:
        too_old = True
    if too_old:
        raise ApronError("clearance.witness.enabled installs the clearance-witness chart, first published with clearance 0.65.0: "
                         f"versions.clearance.chart is {chart!r}")
    wname = str(g("clearance.witness.name", "") or "")
    if not re.fullmatch(r"[a-z0-9][-a-z0-9_]*", wname):
        raise ApronError("clearance.witness.name is the witness's name (lowercase letters, digits, - and _): the name the log's "
                         "operator lists it under")
    logs = [str(k) for k in (g("clearance.witness.logsVkeys", None) or [])]
    if not logs:
        raise ApronError("clearance.witness.logsVkeys is required: the public verifier keys of the logs it cosigns for")
    for k in logs:
        if parse_vkey(k)[1] != 0x01:
            raise ApronError(f"clearance.witness.logsVkeys: {k!r} is not a log's verifier key (type 0x01)")
    host = str(g("clearance.witness.host", "") or f"witness.{domain}")
    if not re.fullmatch(r"[a-z0-9]([-a-z0-9.]*[a-z0-9])?", host):
        raise ApronError("clearance.witness.host is a host name")
    out.update({"CLEARANCE_WITNESS_NAME": wname, "CLEARANCE_WITNESS_HOST": host,
                "CLEARANCE_WITNESS_IMAGE_REPOSITORY": image.split("@", 1)[0], "CLEARANCE_WITNESS_IMAGE_DIGEST": image.split("@", 1)[1],
                "CLEARANCE_WITNESS_KEY_SECRET": str(g("clearance.witness.keySecret", "") or f"hangar-witness-{g('name')}-key"),
                "CLEARANCE_WITNESS_LOGS": json.dumps("\n".join(logs) + "\n"),
                "CLEARANCE_WITNESS_STORAGE_SIZE": str(g("clearance.witness.storage.size", "") or "64Mi"),
                "CLEARANCE_WITNESS_STORAGE_CLASS": str(g("clearance.witness.storage.storageClass", "") or "")})
    return out


def flight_admission_tokens(g):
    """Flight admission on an upper cluster (glidepath ADR-0029 phase 4): tenant pods run Flight images, each carrying
    the promotion attestation the promoter workflow signs, or an allow-listed third-party image. Audit+Warn until
    admission.flight.enforce; the tenant pull secret reads Flight only once admission.flight.pullFromFlight."""
    flight_ns = g("registries.flight.namespace", "") or ""
    promoter = g("promotion.promoter.repo", "") or ""
    on = bool(g("admission.flight.enabled", False))
    if on and not (flight_ns and promoter):
        raise ApronError("admission.flight.enabled needs registries.flight.namespace and promotion.promoter.repo")
    enforce = bool(g("admission.flight.enforce", False))
    return {
        "FLIGHT_PREFIX": f"{g('registries.flight.host', '') or 'ghcr.io'}/{flight_ns}/" if flight_ns else "",
        # The promoter workflow's keyless identity: GitHub Actions OIDC, the workflow file on main.
        "FLIGHT_PROMOTER_SUBJECT_RE": (f"^https://github\\.com/{re.escape(promoter)}/\\.github/workflows/promote\\.yaml"
                                       "@refs/heads/main$") if promoter else "",
        "FLIGHT_ADMISSION_ACTIONS": "[Deny]" if enforce else "[Audit, Warn]",
        "FLIGHT_ADMISSION_FAILURE_POLICY": "Fail" if enforce else "Ignore",
        # With the Argo CD gate on, the plugin's PreSync wait Job runs in the tenant's namespace from clearance-wait,
        # which is not a Flight image: exactly that digest is allowed, nothing else from its repository.
        "FLIGHT_ALLOWED_PREFIXES": json.dumps(list(g("admission.flight.allowedPrefixes", None) or [])
                                              + ([g("versions.clearance.waitImage")] if g("clearance.gate.enabled", False) and g("versions.clearance.waitImage", "") else [])
                                              + ([g("versions.clearance.previousWaitImage")] if g("clearance.gate.enabled", False) and g("versions.clearance.waitImage", "") and g("versions.clearance.previousWaitImage", "") else [])
                                              + ([g("versions.clearance.witnessImage")] if g("clearance.witness.enabled", False) and g("versions.clearance.witnessImage", "") else [])),
        "REGISTRY_PULL_KEY": ("flight-registry-read-dockerconfigjson" if g("admission.flight.pullFromFlight", False)
                              else "registry-credentials-dockerconfigjson"),
    }


def cert_names(g):
    """admission.certificateNames: what a tenant namespace may ask cert-manager for (30-policy/cert-names). `warn` (the default)
    admits and warns, `deny` refuses, `off` renders nothing. Returns the `_certNames` flag (templates/MANIFEST) and the token."""
    mode = g("admission.certificateNames", None)
    mode = "warn" if mode is None else "off" if mode is False else mode  # YAML 1.1 reads a bare off as false
    if mode not in ("warn", "deny", "off"):
        raise ApronError("admission.certificateNames is warn, deny or off")
    return {"_certNames": mode != "off", "CERT_NAMES_ACTIONS": "[Deny]" if mode == "deny" else "[Warn, Audit]"}


def cron_free_duration(value, key):
    """A Go duration of whole minutes or hours (15m, 1h), as Kyverno's ttl controller parses it."""
    value = str(value)
    if not re.fullmatch(r"[1-9][0-9]*[mh]", value):
        raise ApronError(f"{key} is {value!r}: a duration in whole minutes or hours, such as 15m or 1h")
    return value


def go_duration(value, key, zero_ok=False):
    """A Go duration of one whole number and one unit (90s, 10m, 1h), as Argo CD and Kyverno parse their intervals. Zero is refused
    unless zero_ok (a jitter of 0s is valid; a re-check or scan interval of 0 is not)."""
    value = str(value)
    m = re.fullmatch(r"([0-9]+)[smh]", value)
    if not m or (int(m.group(1)) == 0 and not zero_ok):
        raise ApronError(f"{key} is {value!r}: a duration of one number and one unit (s, m or h), such as 90s, 10m or 1h"
                         + ("" if zero_ok else ", above zero"))
    return value


def positive_int(value, key):
    if isinstance(value, bool) or not isinstance(value, int) or value < 1:
        raise ApronError(f"{key} is {value!r}: a whole number of at least 1, or unset for the default")
    return str(value)


def api_load_tokens(g):
    """argocd.{reconciliationTimeout,reconciliationJitter,statusProcessors,operationProcessors} and
    kyverno.{backgroundScanInterval,reportsResyncPeriod,admissionReports,backgroundScanSkipResourceFilters}: unset or empty = the
    knob is left out (the templates' #@if lines), so the render is byte-identical to before; the tokens are then empty."""
    def opt(key, check, **kw):
        v = g(key, None)
        return "" if v in (None, "") else check(v, key, **kw)
    for key in ("kyverno.admissionReports", "kyverno.backgroundScanSkipResourceFilters"):
        if g(key, None) is not None and not isinstance(g(key, None), bool):
            raise ApronError(f"{key} is {g(key, None)!r}: true or false, or unset for the chart's default (true)")
    return {
        "ARGOCD_RECONCILIATION_TIMEOUT": opt("argocd.reconciliationTimeout", go_duration),
        "ARGOCD_RECONCILIATION_JITTER": opt("argocd.reconciliationJitter", go_duration, zero_ok=True),
        "ARGOCD_STATUS_PROCESSORS": opt("argocd.statusProcessors", positive_int),
        "ARGOCD_OPERATION_PROCESSORS": opt("argocd.operationProcessors", positive_int),
        "KYVERNO_BACKGROUND_SCAN_INTERVAL": opt("kyverno.backgroundScanInterval", go_duration),
        "KYVERNO_REPORTS_RESYNC_PERIOD": opt("kyverno.reportsResyncPeriod", go_duration),
    }


def argocd_webhook_tokens(v, g):
    """argocd.webhook: the host of the webhook routes and the Infisical key of the GitHub webhook secret, for both Argo CD
    instances. Empty while argocd.webhook.enabled is off (the files and lines that use them render only when it is on), so a
    cluster that does not ask for it renders byte for byte what it did before; the values are checked when on."""
    problems = argocd_webhook_problems(v)
    if problems:
        raise ApronError(problems[0])
    out = {"ARGOCD_WEBHOOK_HOST": "", "ARGOCD_WEBHOOK_SECRET_KEY": ""}
    if g("argocd.webhook.enabled", None) is not True:
        return out
    out.update({"ARGOCD_WEBHOOK_HOST": str(g("argocd.webhook.host")), "ARGOCD_WEBHOOK_SECRET_KEY": str(g("argocd.webhook.secretRef.key"))})
    return out


def cron_schedule(value, key):
    value = str(value)
    if len(value.split()) != 5:
        raise ApronError(f"{key} is a five-field cron expression")
    return value


def gate_concurrency(g):
    """glidepath.gateConcurrency: a whole number of at least 1 (unset or empty = no limit, returns 0 and the values are left out)."""
    v = g("glidepath.gateConcurrency", None)
    if v in (None, ""):
        return 0
    if isinstance(v, bool) or not isinstance(v, int) or v < 1:
        raise ApronError(f"glidepath.gateConcurrency is {v!r}: a whole number of at least 1, or unset for no limit")
    return v


def gitops_pipeline_provenance(g):
    """glidepath.gitopsRepoProvenance: default_branch or source (unset or empty = the chart's default, the values are left out)."""
    v = g("glidepath.gitopsRepoProvenance", None)
    if v in (None, ""):
        return ""
    if v not in ("default_branch", "source"):
        raise ApronError(f"glidepath.gitopsRepoProvenance is {v!r}: default_branch, source, or unset (Pipelines-as-Code's pipelinerun_provenance)")
    return v


def gate_mode(g):
    """glidepath.gateMode: fanout or orchestrated (unset or empty = the chart's default, fanout, and the value is left out).
    orchestrated needs glidepath.gitopsRepoProvenance: default_branch; Glidepath's app chart refuses to render without it, so every
    app's Application would fail to sync."""
    v = g("glidepath.gateMode", None)
    if v in (None, ""):
        return ""
    if v not in ("fanout", "orchestrated"):
        raise ApronError(f"glidepath.gateMode is {v!r}: fanout (default) or orchestrated")
    if v == "orchestrated" and gitops_pipeline_provenance(g) != "default_branch":
        raise ApronError("glidepath.gateMode is orchestrated: it needs glidepath.gitopsRepoProvenance: default_branch")
    return v


def gate_parallelism(g):
    """glidepath.gateParallelism: a whole number from 1 to 99 (unset or empty = the chart's default, 3, and the value is left out)."""
    v = g("glidepath.gateParallelism", None)
    if v in (None, ""):
        return ""
    if isinstance(v, bool) or not isinstance(v, int) or not 1 <= v <= 99:
        raise ApronError(f"glidepath.gateParallelism is {v!r}: a whole number from 1 to 99, or unset for 3")
    return str(v)


def glidepath_run_tokens(g):
    """glidepath-api's PipelineRun policies (30-policy/kyverno-policies/tower-identity-writes.yaml, pipeline trust T5): the
    per-task accounts of Glidepath's run admission (versions.glidepathRunTasks, checked against the pinned Glidepath by
    hack/glidepath_tasks.py), and glidepath.sourceIsolation, which sets the action of the isolation rule here AND of Glidepath's
    own cicd-run-source-isolation binding (cicdRunAdmission.sourceIsolationActions in the control plane's values), so the two
    creators of a run are held to the same rule at the same time."""
    lists = g("versions.glidepathRunTasks", None) or {}
    mode = str(g("glidepath.sourceIsolation", "") or "deny")
    if mode not in ("deny", "warn"):
        raise ApronError(f"glidepath.sourceIsolation is {mode!r}: deny (default) or warn (only while upgrading to a Glidepath that "
                         "generates the source-runner entries; glidepath docs/admin/security.md, upgrade note)")
    shape = str(g("glidepath.runShape", "") or "deny")
    if shape not in ("deny", "warn"):
        raise ApronError(f"glidepath.runShape is {shape!r}: deny (default) or warn (only while upgrading)")
    rp = g("glidepath.refProtection", None)
    rp = "off" if rp is False else str(rp if rp not in (None, "") else "required")  # a bare YAML off reads as false
    if rp not in ("required", "off"):
        raise ApronError(f"glidepath.refProtection is {rp!r}: required (default) or off")
    classes = g("glidepath.runStorageClasses", None) or []
    if not isinstance(classes, list) or not all(isinstance(c, str) and c for c in classes):
        raise ApronError("glidepath.runStorageClasses must be a list of StorageClass names")
    sources = dict(lists.get("sourceTasks") or {})
    return {
        "GLIDEPATH_SOURCE_TASKS": json.dumps(sources, sort_keys=True),
        "GLIDEPATH_SOURCE_TASK_PIPELINES": json.dumps(sorted(sources)),
        "GLIDEPATH_PUSHER_TASKS": json.dumps(dict(lists.get("pusherTasks") or {}), sort_keys=True),
        "GLIDEPATH_CLOUD_DEPLOYER_TASKS": json.dumps(dict(lists.get("cloudDeployerTasks") or {}), sort_keys=True),
        "GLIDEPATH_RECORD_WRITER_TASKS": json.dumps(dict(lists.get("recordWriterTasks") or {}), sort_keys=True),
        "GLIDEPATH_CLEARANCE_TASKS": json.dumps(dict(lists.get("clearanceTasks") or {}), sort_keys=True),
        "GLIDEPATH_TEST_RUNNER_TASKS": json.dumps(dict(lists.get("testRunnerTasks") or {}), sort_keys=True),
        "GLIDEPATH_RUN_SHAPE_ACTIONS": "[Deny]" if shape == "deny" else "[Warn, Audit]",
        "GLIDEPATH_REF_PROTECTION": json.dumps(rp),
        # Pipelines-as-Code's per-repository concurrency limit for every app's Repository CRs (omitted from the values when unset).
        "GLIDEPATH_GATE_CONCURRENCY": str(gate_concurrency(g)),
        # Where Pipelines-as-Code reads every gitops repository's .tekton files from (omitted from the values when unset).
        "GLIDEPATH_GITOPS_PROVENANCE": gitops_pipeline_provenance(g),
        # How every app's gitops repository runs its pull request gates (each omitted from the values when unset).
        "GLIDEPATH_GATE_MODE": gate_mode(g),
        "GLIDEPATH_GATE_PARALLELISM": gate_parallelism(g),
        "GLIDEPATH_API_STORAGE_CLASSES": json.dumps(classes),
        "GLIDEPATH_SOURCE_ISOLATION_ACTIONS": "[Deny]" if mode == "deny" else "[Warn, Audit]",
    }


def _cel_safe_url(key, url):
    """An http(s) URL that can sit in a single-quoted CEL string literal: parsed with urllib (an IPv6 host in brackets is fine),
    with a host, a valid port, no user info, query or fragment, and no quote, backslash, space or control character, the only
    characters that could end the literal or change what it says."""
    bad = ApronError(f"{key} is {url!r}: an http(s) URL (scheme, host, optional port and path) with no quote, backslash or space")
    if any(c in url for c in "'\"\\") or any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in url):
        raise bad
    try:
        u = urllib.parse.urlsplit(url)
        u.port  # noqa: B018 - raises ValueError for a port that is not a number in range
    except ValueError:
        raise bad from None
    if u.scheme not in ("http", "https") or not u.hostname or u.username is not None or u.password is not None or u.query or u.fragment:
        raise bad


def _client_setting(g, key, default):
    """An optional Clearance-client setting (apronlib.client_setting_problem says which are valid); `default` (today's value) when unset."""
    val = g(key, None)
    problem = client_setting_problem(key, val)
    if problem:
        raise ApronError(problem)
    return default if val is None or val == "" else val


def clearance_admission_tokens(g):
    """The Clearance gate on an upper cluster (clearance G-ARGO-2, templates/56-clearance-gate): the wait Job's pins and the
    accounts the agent chart's own admission policy names. The policy is the chart's (admission.enabled): Warn until
    clearance.gate.enforce, which the agent Application passes as gate.enforce."""
    # clearance.gate.waitCAConfigMap (I-43, A-17): the ConfigMap (key ca.crt) the wait Job may mount as its CA, the
    # trust-manager Bundle's target in each destination namespace. Unset: the policy renders byte for byte as before and
    # refuses any second volume. Only read under `#@if clearance.gate.waitCAConfigMap`; it is a CEL string literal there, so
    # it must be a ConfigMap name (a DNS subdomain: no quote can reach the expression).
    wait_ca = g("clearance.gate.waitCAConfigMap", None)
    if wait_ca is not None and wait_ca != "" and not (
            isinstance(wait_ca, str) and len(wait_ca) <= 253 and
            re.fullmatch(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*", wait_ca)):
        raise ApronError(f"clearance.gate.waitCAConfigMap is {wait_ca!r}: a ConfigMap name (a DNS subdomain), the trust-manager "
                         "Bundle the wait Job mounts its CA from; unset for none")
    gate_ca = g("clearance.gate.caConfigMap", None)
    if gate_ca is not None and gate_ca != "" and not (
            isinstance(gate_ca, str) and len(gate_ca) <= 253 and
            re.fullmatch(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*", gate_ca)):
        raise ApronError(f"clearance.gate.caConfigMap is {gate_ca!r}: a ConfigMap name (a DNS subdomain), the cluster CA's "
                         "ConfigMap the plugin and the agent trust; unset for none")
    inject = g("clearance.gate.waitCAInject", None)
    if inject is not None and not isinstance(inject, bool):
        raise ApronError("clearance.gate.waitCAInject is true or false")
    if inject and not wait_ca:
        raise ApronError("clearance.gate.waitCAInject needs clearance.gate.waitCAConfigMap: the plugin would inject a CA volume "
                         "the admission policy refuses (set the policy's key first, plan step 5a)")
    # clearance.gate.fsSandbox (A-24): the plugin's CLEARANCE_CMP_FS_SANDBOX (clearance docs/install-argocd-plugin.md). Unset: nothing
    # renders and the plugin's default (try) applies. Only read under `#@if clearance.gate.fsSandbox`.
    fs_sandbox = g("clearance.gate.fsSandbox", None)
    if fs_sandbox is not None and fs_sandbox not in ("try", "require", "off"):
        raise ApronError(f"clearance.gate.fsSandbox is {fs_sandbox!r}: try, require or off (the plugin's CLEARANCE_CMP_FS_SANDBOX); unset for the plugin's default")
    ns = g("clearance.namespace", None) or "clearance-system"
    gate_url = g("clearance.gate.url", "") or f"http://clearance-core.{ns}.svc:8080"
    # clearance.gate.statusURL (W-23; clearance 0.67.0 CF-13): the base URL the wait Job reads the core's /readyz from, the
    # core's clearance-core-status Service (it keeps a chain-suspect core's endpoints, so the wait stops at once with the
    # reason). Step 1 pins it: the admission exemption admits a third variable, CLEARANCE_STATUS_URL, exactly this value, and
    # the agent chart gets waitJob.statusURL. Step 2, a later render once step 1 has rolled out, is
    # clearance.gate.statusURLInject: the plugin passes it to the wait Job. Unset: nothing changes. Only read under
    # `#@if clearance.gate.statusURL`; it is a CEL string literal there.
    status_url = g("clearance.gate.statusURL", None)
    if status_url is not None and status_url != "":
        if not isinstance(status_url, str):
            raise ApronError("clearance.gate.statusURL is a URL string; unset for none")
        _cel_safe_url("clearance.gate.statusURL", status_url)
        if not re.fullmatch(r"[A-Za-z0-9._:/@=,+-]+", status_url):
            raise ApronError(f"clearance.gate.statusURL is {status_url!r}: letters, digits and . _ : / @ = , + - only "
                             "(the agent chart embeds it in its admission policy)")
    status_inject = g("clearance.gate.statusURLInject", None)
    if status_inject is not None and not isinstance(status_inject, bool):
        raise ApronError("clearance.gate.statusURLInject is true or false")
    if status_inject and not status_url:
        raise ApronError("clearance.gate.statusURLInject needs clearance.gate.statusURL: the plugin would give the wait Job a "
                         "CLEARANCE_STATUS_URL the admission policy refuses (set statusURL first and let it roll out)")
    # clearance.gate.trustedKeyThumbprints (clearance 0.77.0, docs/gate/trust-model.md): the core's signing keys by RFC 7638
    # thumbprint. Step 1 gives them to the agent; step 2, a later render once step 1 has rolled out, is trustedKeysInject: the
    # plugin gets them too and passes them to the wait Job. Unset: nothing changes.
    keys = g("clearance.gate.trustedKeyThumbprints", None)
    if keys is None or keys == "":
        keys = []
    if not isinstance(keys, list) or len(keys) > 16 or len(set(map(str, keys))) != len(keys) or not all(
            isinstance(k, str) and re.fullmatch(r"[A-Za-z0-9_-]{43}", k) for k in keys):
        raise ApronError("clearance.gate.trustedKeyThumbprints is a list of up to 16 different RFC 7638 thumbprints, 43 "
                         "characters each (clearance keys thumbprint); unset for none")
    keys_inject = g("clearance.gate.trustedKeysInject", None)
    if keys_inject is not None and not isinstance(keys_inject, bool):
        raise ApronError("clearance.gate.trustedKeysInject is true or false")
    if keys_inject and not keys:
        raise ApronError("clearance.gate.trustedKeysInject needs clearance.gate.trustedKeyThumbprints (set the thumbprints "
                         "first and let the agent roll out)")
    prev_url = str(g("clearance.gate.previousURL", "") or "")
    if prev_url:
        _cel_safe_url("clearance.gate.previousURL", prev_url)
        if prev_url == gate_url:
            raise ApronError("clearance.gate.previousURL equals clearance.gate.url: remove it (it is for the one release after a url change)")
        _cel_safe_url("clearance.gate.url (with previousURL set)", gate_url)
    return {
        "CLEARANCE_GATE_WAIT_CA_CONFIGMAP": wait_ca or "",
        "CLEARANCE_GATE_FS_SANDBOX": fs_sandbox or "",
        # clearance.gate.statusURL: the wait Job's CLEARANCE_STATUS_URL. Only read under `#@if clearance.gate.statusURL`.
        "CLEARANCE_GATE_STATUS_URL": status_url or "",
        # clearance.gate.trustedKeyThumbprints: a JSON list for the agent chart, comma separated for the plugin. Only read under
        # `#@if clearance.gate.trustedKeyThumbprints` and `#@if clearance.gate.trustedKeysInject`.
        "CLEARANCE_GATE_TRUSTED_KEYS": json.dumps(keys),
        "CLEARANCE_GATE_TRUSTED_KEYS_ENV": ",".join(keys),
        # clearance.gate.caConfigMap (A-19): the ConfigMap (key ca.crt) the plugin sidecar (argocd-apps) and the agent
        # (clearance-system) trust as extra roots for an https core and API. Only read under `#@if clearance.gate.caConfigMap`.
        "CLEARANCE_GATE_CA_CONFIGMAP": gate_ca or "",
        # Argo CD's apps controller on this cluster as the agent chart's argocd.applicationControllerServiceAccount
        # (<namespace>/<name>): the one identity its admission policy lets write a protected namespace.
        "CLEARANCE_GATE_ARGOCD_SA": (g("clearance.gate.argocdServiceAccount", None) or "argocd-apps:argocd-application-controller").replace(":", "/", 1),
        # The pinned wait image the policy exempts as G-ARGO-4's injected PreSync Job: the same digest reference the
        # plugin injects (versions.clearance.waitImage, required with clearance.gate.enabled); empty = no exemption.
        "CLEARANCE_GATE_WAIT_IMAGE": g("versions.clearance.waitImage", "") or "",
        # The agent chart's waitJob.previousImage (I-59): versions.clearance.previousWaitImage, the same previous digest the
        # exemption and Flight admission admit. Only read under `#@if _agentWaitPreviousImage`.
        "CLEARANCE_GATE_PREVIOUS_WAIT_IMAGE": g("versions.clearance.previousWaitImage", "") or "",
    }


def manifest(root):
    rules = []
    with open(os.path.join(root, "templates", "MANIFEST")) as f:
        for n, line in enumerate(f, 1):
            s = line.split("#", 1)[0].strip() if not line.lstrip().startswith("#") else ""
            if not s:
                continue
            path, _, cond = s.partition(" ")
            rules.append((path, cond.strip(), n))
    return rules


def selected(rel, rules, v):
    best = None
    for path, cond, n in rules:
        if rel == path or (path.endswith("/") and rel.startswith(path)):
            if best is None or len(path) > len(best[0]):
                best = (path, cond, n)
    if best is None:
        return True
    try:
        return evaluate(best[1], v)
    except ApronError as e:
        raise ApronError(f"templates/MANIFEST:{best[2]}: {e}")


def render_text(text, rel, v, toks, errors):
    out, cond, start = [], None, 0
    for n, line in enumerate(text.split("\n"), 1):
        s = line.strip()
        if s.startswith("#@if "):
            if cond is not None:
                errors.append(f"{rel}:{n}: nested #@if (not supported)")
            try:
                cond = evaluate(s[5:], v)
            except ApronError as e:
                errors.append(f"{rel}:{n}: {e}")
                cond = False
            start = n
            continue
        if s == "#@end":
            if cond is None:
                errors.append(f"{rel}:{n}: #@end without #@if")
            cond = None
            continue
        if cond is False:
            continue

        def sub(m):
            k = m.group(1)
            if k not in toks:
                errors.append(f"{rel}:{n}: unknown token @@{k}@@")
                return m.group(0)
            if toks[k] == "" and k not in MAY_BE_EMPTY:
                errors.append(f"{rel}:{n}: token @@{k}@@ has no value for this cluster")
            return toks[k]

        line = TOKEN.sub(sub, line)
        if "@@" in line and not any(e.startswith(f"{rel}:{n}:") for e in errors):
            errors.append(f"{rel}:{n}: leftover '@@' after substitution")
        out.append(line)
    if cond is not None:
        errors.append(f"{rel}:{start}: #@if without #@end")
    return "\n".join(out)


def tenant_gated_set_flags(g):
    """clearance.gate.agent.gatedSet (W-43): the tenant-onboarding chart renders a second ApplicationSet,
    tenant-onboarding-gated, for the environments whose identity.yaml says `clearanceGate: true` (Airframe
    ApplicationEnvironment spec.clearanceGate), and tenant-onboarding stops generating them. clearance.gate.agent.gatedSetHandover
    opens the handover window (both sets applicationsSync: create-update). Both default off; off, the chart is what it was.
    Returned as the `_tenantGatedSet` / `_tenantGatedHandover` values the templates' #@if lines read."""
    gated, handover = g("clearance.gate.agent.gatedSet", None), g("clearance.gate.agent.gatedSetHandover", None)
    for key, val in (("gatedSet", gated), ("gatedSetHandover", handover)):
        if val is not None and not isinstance(val, bool):
            raise ApronError(f"clearance.gate.agent.{key} is true or false")
    wprobs, window, held = gate_migration_window(g)
    if wprobs:
        raise ApronError(wprobs[0])
    if gated:
        # Only where the agent runs the annotation opt-in: the gated set exists for the agent, and without it the set's
        # Applications would sit annotated with nothing to switch them (and nothing to un-switch them).
        gate_here = g("zone", "") == "upper" or bool(g("clearance.gate.lowerZone", False))
        if not (gate_here and g("clearance.gate.enabled", False) and g("clearance.gate.agent", None) and g("clearance.gate.agent.optIn", False)):
            raise ApronError("clearance.gate.agent.gatedSet needs the gate and its agent on this cluster (clearance.gate.enabled, clearance.gate.agent, "
                             "clearance.gate.agent.optIn: true, and zone: upper or clearance.gate.lowerZone: true)")
        # Not with tenantPlugin (default true): tenant-onboarding would give an environment the static plugin source, and a
        # handover into the gated set keeps that source (its ignore rule preserves /spec/sources), so the agent refuses the
        # Application ("on the plugin and the agent did not put it there") and it stays on a static plugin source the gated set
        # never updates. Which environments are gated is data (identity.yaml), not known here, so the combination is refused.
        # The one exception is the migration window (clearance.gate.migration, apron README "Migrating off the static plugin"):
        # it names the apps moving now, each by the runbook (paused, handed over, its sources put back on Helm by hand), and
        # holds every other app of clearance.gate.apps in tenant-onboarding, so none of those can reach the gated set on the plugin.
        if g("clearance.gate.tenantPlugin", None) is not False and not window:
            raise ApronError("clearance.gate.agent.gatedSet needs clearance.gate.tenantPlugin: false: an Application tenant-onboarding put on the "
                             "static plugin keeps that source when it is handed over to tenant-onboarding-gated, and the agent refuses to switch it "
                             "(apron README, \"Gated environments\"; to move apps off the plugin one at a time, the migration window, "
                             "clearance.gate.migration)")
    if handover and not gated:
        raise ApronError("clearance.gate.agent.gatedSetHandover is the handover window between tenant-onboarding and tenant-onboarding-gated: it needs clearance.gate.agent.gatedSet")
    return {"_tenantGatedSet": bool(gated), "_tenantGatedHandover": bool(handover),
            "_tenantMigrationWindow": bool(window), "_tenantWindowHeld": bool(window and held)}


def tenant_window_tokens(g):
    """The migration window's one token: the apps of clearance.gate.apps outside the window, as a YAML flow list, for the
    generator selectors that hold them in tenant-onboarding (only under `#@if _tenantWindowHeld`)."""
    _, window, held = gate_migration_window(g)
    return {"TENANT_WINDOW_HELD_APPS": json.dumps(held) if window else ""}


def tenant_sync_paused_flags(g):
    """tenantOnboarding.syncPaused: the `_tenantSyncPaused` flag the tenant-onboarding template's #@if lines read, and the
    regex over "<appName>/<env>" its templatePatch matches (TENANT_SYNC_PAUSED_REGEX). Unset: off, and the chart is byte for
    byte what it was. App and env are DNS labels (checked), so the regex needs no escaping."""
    probs, pairs = tenant_sync_paused(g)
    if probs:
        raise ApronError(probs[0])
    return {"_tenantSyncPaused": bool(pairs), "TENANT_SYNC_PAUSED_REGEX": f"^({'|'.join(pairs)})$" if pairs else ""}


# The ServiceAccount argocd-apps-install's ApplicationSet controller runs as: the argo-cd chart's default
# (applicationSet.serviceAccount.name), which argocd-apps-install does not override (tests/run.sh checks it).
APPSET_CONTROLLER_SA = "argocd-applicationset-controller"
# A ServiceAccount name: a DNS subdomain (RFC 1123, at most 253 characters), matched with fullmatch (no trailing newline).
_DNS_SUBDOMAIN = re.compile(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*")


def tenant_delete_guard(g):
    """tenantOnboarding.deleteGuard (W-46 option (d); hangar specs/plans/w46-clearancegate-flip-guard.md): the tenant-onboarding
    chart renders a ValidatingAdmissionPolicy that refuses the ApplicationSet controller's DELETE of an Application that
    tenant-onboarding or tenant-onboarding-gated controls. Off by default (nothing renders: the chart is byte for byte what it
    was); `enabled: true` per cluster turns it on. `validationActions` is Audit (the default, the first rollout step) or Deny.
    `controllerServiceAccount` is the controller's ServiceAccount in argocd-apps (default: the chart's). Returns the
    `_tenantDeleteGuard` flag (templates/MANIFEST) and the two tokens."""
    enabled = g("tenantOnboarding.deleteGuard.enabled", None)
    actions = g("tenantOnboarding.deleteGuard.validationActions", None)
    sa = g("tenantOnboarding.deleteGuard.controllerServiceAccount", None)
    block = g("tenantOnboarding.deleteGuard", None)
    if block is not None and not isinstance(block, dict):
        raise ApronError("tenantOnboarding.deleteGuard is a mapping: {enabled, validationActions, controllerServiceAccount}")
    if enabled is not None and not isinstance(enabled, bool):
        raise ApronError("tenantOnboarding.deleteGuard.enabled is true or false")
    if actions is not None and actions not in ("Audit", "Deny"):
        raise ApronError("tenantOnboarding.deleteGuard.validationActions is Audit or Deny")
    # A CEL string literal in the policy: a DNS subdomain only (no quote, no newline), so it cannot end the literal.
    if sa is not None and not (isinstance(sa, str) and len(sa) <= 253 and _DNS_SUBDOMAIN.fullmatch(sa)):
        raise ApronError("tenantOnboarding.deleteGuard.controllerServiceAccount is a ServiceAccount name (a DNS subdomain)")
    return {
        "_tenantDeleteGuard": bool(enabled),
        "TENANT_DELETE_GUARD_ACTIONS": actions or "Audit",
        "TENANT_DELETE_GUARD_USER": f"system:serviceaccount:argocd-apps:{sa or APPSET_CONTROLLER_SA}",
    }


# The first clearance-observe-k8s chart without Hangar's defaults (clearance OS-10, clearance#350): from it, Apron supplies the
# Hangar-only noise rules and names the gated controller as argocd.applicationControllerServiceAccount. Older charts carry
# those rules themselves and render a string extraNoise entry verbatim (the loader would refuse it), so they get neither.
OBSERVE_OWN_DEFAULTS_CHART = (0, 69, 0)


def observe_own_defaults_flag(g):
    """`_observeOwnDefaults`: versions.clearance.observeK8sChart is OBSERVE_OWN_DEFAULTS_CHART or later. Off, the collector's values
    are what they were before OS-10 (the chart's own defaults supply the rules)."""
    m = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)", str(g("versions.clearance.observeK8sChart", "") or ""))
    return {"_observeOwnDefaults": bool(m) and tuple(int(x) for x in m.groups()) >= OBSERVE_OWN_DEFAULTS_CHART}


def agent_wait_previous_flag(g):
    """versions.clearance.previousWaitImage to the agent chart's waitJob.previousImage (I-59, clearance#218; agent chart 0.56.0):
    the agent and its grant-expiry webhook then accept a wait Job on the previous image too, for the one release of a wait-image
    rollover, instead of reporting it out-of-band. On only with the gate and its agent, previousWaitImage set and an agent chart
    of 0.56.0 or later (an older chart has no such value; check.py refuses that combination). Returned as the
    `_agentWaitPreviousImage` value the agent template's #@if reads; off, the agent renders as before."""
    if not (g("clearance.gate.enabled", False) is True and g("clearance.gate.agent", None) and g("versions.clearance.waitImage", "")
            and g("versions.clearance.previousWaitImage", "")):
        return {"_agentWaitPreviousImage": False}
    m = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)", str(g("versions.clearance.argocdAgentChart", "") or ""))
    return {"_agentWaitPreviousImage": bool(m) and tuple(int(x) for x in m.groups()) >= (0, 56, 0)}


# The gate's rollout-order hook (I-77; README.md, "Rollout order for Clearance releases"): where its checks look.
ROLLOUT_ORDER_REPO_SERVER = "argocd-apps/argocd-apps-repo-server"
ROLLOUT_ORDER_AGENT_NAMESPACE = "clearance-system"
ROLLOUT_ORDER_GATE_POLICY = "clearance-protected-writes"
ROLLOUT_ORDER_FLIGHT_POLICY = "flight-only-images"
ROLLOUT_ORDER_TIMEOUT_SECONDS = 600


def rollout_order_flags(g):
    """I-77: the PreSync hook in argocd-apps-install that holds a repo-server wait-image change until the policies admit the new
    wait image and the gate's agent runs it, Ready. On with the gate on a cluster that renders its policies (zone upper or
    clearance.gate.lowerZone), unless clearance.gate.rolloutOrder is false. `_rolloutOrderFlight`: Flight admission's
    flight-only-images is rendered too (the same condition as templates/MANIFEST's flight-images.yaml), so the hook checks it.
    Off: argocd-apps-install renders byte for byte as before."""
    order = g("clearance.gate.rolloutOrder", None)
    gate = g("clearance.gate.enabled", False) is True
    if gate and order is not None and not isinstance(order, bool):
        raise ApronError("clearance.gate.rolloutOrder is true or false")
    on = gate and order is not False and (g("zone", "") == "upper" or g("clearance.gate.lowerZone", False) is True)
    flight = on and bool(g("components.policy", False)) and g("zone", "") == "upper" and bool(g("admission.flight.enabled", False))
    return {"_rolloutOrder": on, "_rolloutOrderFlight": flight}


def rollout_order_tokens(g):
    """The hook's checks as one JSON document (the Job's CHECKS) and the Deployments its ClusterRole may read. Only read under
    `#@if _rolloutOrder`. The policy and Deployment names are the ones the agent chart renders (admission.enabled, 56-clearance-gate/agent/application.yaml,
    30-policy/kyverno-policies/flight-images.yaml) and the agent chart's (its Deployment, and clearance-grant-expiry with
    grantExpiry.enabled)."""
    flags = rollout_order_flags(g)
    if not flags["_rolloutOrder"]:
        return {k: "" for k in ("CLEARANCE_ROLLOUT_ORDER_CHECKS", "CLEARANCE_ROLLOUT_ORDER_DEPLOYMENTS",
                                "CLEARANCE_ROLLOUT_ORDER_TIMEOUT", "CLEARANCE_ROLLOUT_ORDER_DEADLINE")}
    policies = [{"name": ROLLOUT_ORDER_GATE_POLICY, "kind": "vap",
                 "path": f"/apis/admissionregistration.k8s.io/v1/validatingadmissionpolicies/{ROLLOUT_ORDER_GATE_POLICY}"}]
    if flags["_rolloutOrderFlight"]:
        policies.append({"name": ROLLOUT_ORDER_FLIGHT_POLICY, "kind": "kyverno",
                         "path": f"/apis/policies.kyverno.io/v1/validatingpolicies/{ROLLOUT_ORDER_FLIGHT_POLICY}"})
    agent = None
    if g("clearance.gate.agent", None):
        repo, _, digest = (g("versions.clearance.argocdAgentImage", "") or "").partition("@")
        deps = [f"{ROLLOUT_ORDER_AGENT_NAMESPACE}/clearance-argocd-agent"]
        ge = g("clearance.gate.agent.grantExpiry", None)
        if isinstance(ge, dict) and ge.get("enabled") is True:
            deps.append(f"{ROLLOUT_ORDER_AGENT_NAMESPACE}/clearance-grant-expiry")
        # The image the agent Application sets (repository:v<chart>@<digest>, CLEARANCE_AGENT_IMAGE_TAG).
        agent = {"image": f"{repo}:v{g('versions.clearance.argocdAgentChart', '')}@{digest}", "deployments": deps}
    checks = {"waitImage": g("versions.clearance.waitImage", "") or "", "repoServer": ROLLOUT_ORDER_REPO_SERVER,
              "container": "clearance-cmp", "policies": policies, "agent": agent}
    names = [ROLLOUT_ORDER_REPO_SERVER.split("/", 1)[1]] + [d.split("/", 1)[1] for d in (agent or {}).get("deployments", [])]
    return {
        # A YAML double-quoted scalar holding the JSON (json.dumps twice); the hook's argo-cd chart runs extraObjects through
        # Helm's tpl, and compact JSON never has two opening braces in a row.
        "CLEARANCE_ROLLOUT_ORDER_CHECKS": json.dumps(json.dumps(checks, separators=(",", ":"))),
        "CLEARANCE_ROLLOUT_ORDER_DEPLOYMENTS": json.dumps(names),
        "CLEARANCE_ROLLOUT_ORDER_TIMEOUT": str(ROLLOUT_ORDER_TIMEOUT_SECONDS),
        "CLEARANCE_ROLLOUT_ORDER_DEADLINE": str(ROLLOUT_ORDER_TIMEOUT_SECONDS + 120),
    }


def render(v, out_dir, root=ROOT):
    tdir = os.path.join(root, "templates")
    rules = manifest(root)
    signing_dir_check(out_dir)
    guard = tenant_delete_guard(lambda k, d=None: get(v, k, d))
    v = dict(v, _dir=os.path.abspath(out_dir), _tenantDeleteGuard=guard["_tenantDeleteGuard"],
             _certNames=cert_names(lambda k, d=None: get(v, k, d))["_certNames"],
             **tenant_gated_set_flags(lambda k, d=None: get(v, k, d)),
             _tenantSyncPaused=tenant_sync_paused_flags(lambda k, d=None: get(v, k, d))["_tenantSyncPaused"],
             **agent_wait_previous_flag(lambda k, d=None: get(v, k, d)),
             **observe_own_defaults_flag(lambda k, d=None: get(v, k, d)),
             # `_autopilotClearanceApiHttp`: the Go gateway's CLEARANCE_API_URL is plain http, so CLEARANCE_API_ALLOW_HTTP applies.
             _autopilotClearanceApiHttp=str(get(v, "autopilot.gateway.clearanceApiURL") or "http://").lower().startswith("http://"),
             # `_autopilotPreflight`: autopilot.gateway.go.preflight is on (autopilot_preflight).
             _autopilotPreflight=autopilot_preflight(lambda k, d=None: get(v, k, d))["on"],
             # `_autopilotSessionReader`: preflight is on with clearanceSessionReader (the chart's api.sessionReaders).
             _autopilotSessionReader=autopilot_preflight(lambda k, d=None: get(v, k, d))["sessionReader"],
             **rollout_order_flags(lambda k, d=None: get(v, k, d)))
    toks = tokens(v)
    errors, files = [], {}
    for d, dirs, fs in os.walk(tdir):
        dirs.sort()
        for f in sorted(fs):
            rel = os.path.relpath(os.path.join(d, f), tdir)
            if rel in NEVER_RENDER or not selected(rel, rules, v):
                continue
            with open(os.path.join(d, f)) as fh:
                text = fh.read()
            files[rel] = render_text(text, rel, v, toks, errors)
    if errors:
        raise ApronError("render failed:\n  " + "\n  ".join(errors))
    for rel in files:
        if rel.split("/")[0] in KEEP:
            raise ApronError(f"templates/{rel} would overwrite a file Apron never touches")
    os.makedirs(out_dir, exist_ok=True)
    state = os.path.join(out_dir, STATE)
    before = set()
    if os.path.exists(state):
        with open(state) as fh:
            before = {l.strip() for l in fh if l.strip()}
    added, changed, removed = [], [], []
    for rel, text in sorted(files.items()):
        p = os.path.join(out_dir, rel)
        old = open(p).read() if os.path.exists(p) else None
        if old == text:
            continue
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w") as fh:
            fh.write(text)
        (changed if old is not None else added).append(rel)
    for rel in sorted(before - set(files)):
        if rel.split("/")[0] in KEEP:
            continue
        p = os.path.join(out_dir, rel)
        if os.path.exists(p):
            os.remove(p)
            removed.append(rel)
            d = os.path.dirname(p)
            while d != os.path.abspath(out_dir) and os.path.isdir(d) and not os.listdir(d):
                os.rmdir(d)
                d = os.path.dirname(d)
    with open(state, "w") as fh:
        fh.write("# Files apron render wrote here; it removes the ones it stops rendering. Do not edit.\n")
        fh.write("\n".join(sorted(files)) + "\n")
    return files, added, changed, removed


def cli_values(v):
    """The resolved values plus the derived keys the apron CLI reads (its contract)."""
    rt = get(v, "runtime.type")
    out = json.loads(json.dumps(v))
    out["context"] = v["name"]
    out.pop("_runtimeOwnedSet", None)
    out["runtime"] = {
        "type": rt,
        "nodeExec": get(v, "runtime.nodeExec", ""),
        "controlPlane": get(v, "runtime.controlPlane") or {},
        "kiac": get(v, "runtime.kiac") or {},
        "kind": {**(get(v, "runtime.kind") or {}), "config": get(v, "runtime.kind.config")} if rt == "kind" else {},
        "existing": get(v, "runtime.existing") or {},
        "eks": get(v, "runtime.eks") or {},
    }
    if rt == "kind" and get(v, "runtime.cni.manifest"):
        out["cni"] = {"name": get(v, "runtime.cni.name"), "version": get(v, "runtime.cni.version"),
                      "manifest": get(v, "runtime.cni.manifest")}
    out["argocd"] = {"platform": {"install": "01-argocd-platform/install.yaml"},
                     "apps": {"application": "01-argocd-platform/argocd-apps-install/application.yaml"}}
    out["rootApp"] = "root-app-of-apps.yaml"
    # generated secret values never leave the cluster repo: drop them from the printed values
    out.pop("generated", None)
    secrets = [{
        "namespace": "argocd", "name": f"argocd-repo-creds-{get(v, 'scm.owner')}",
        "why": "Argo CD reads this cluster's private repos before External Secrets exists",
        "create": (f"kubectl --context {v['name']} -n argocd create secret generic argocd-repo-creds-"
                   f"{get(v, 'scm.owner')} --from-literal=type=git --from-literal=url=https://{get(v, 'scm.host')}/"
                   f"{get(v, 'scm.owner')} --from-literal=username=<value> --from-literal=password=<value> && "
                   f"kubectl --context {v['name']} -n argocd label secret argocd-repo-creds-{get(v, 'scm.owner')} "
                   "argocd.argoproj.io/secret-type=repo-creds"),
    }]
    if get(v, "infisical.host"):
        secrets += [
            {"namespace": "infisical", "name": "infisical-secrets",
             "why": "Infisical's root encryption key; losing it loses every secret",
             "create": (f"kubectl --context {v['name']} create namespace infisical; kubectl --context {v['name']} -n "
                        "infisical create secret generic infisical-secrets --from-literal=ENCRYPTION_KEY=<value: "
                        "openssl rand -hex 16> --from-literal=AUTH_SECRET=<value: openssl rand -base64 32> "
                        f"--from-literal=SITE_URL=http://infisical.{v['domain']}")},
            {"namespace": "infisical", "name": "infisical-bootstrap-credentials",
             "why": "first admin for the chart's autoBootstrap Job",
             "create": (f"kubectl --context {v['name']} -n infisical create secret generic "
                        "infisical-bootstrap-credentials --from-literal=INFISICAL_ADMIN_EMAIL=<value> "
                        "--from-literal=INFISICAL_ADMIN_PASSWORD=<value: openssl rand -base64 24> "
                        "--from-literal=INFISICAL_ADMIN_ORGANIZATION=hangar")},
        ]
    elif get(v, "components.externalSecrets"):
        secrets.append({
            "namespace": "crossplane-system", "name": "provider-infisical-creds",
            "why": "a universal-auth machine identity for this cluster, made in the hub's Infisical",
            "create": (f"kubectl --context {v['name']} create namespace crossplane-system; kubectl --context "
                       f"{v['name']} -n crossplane-system create secret generic provider-infisical-creds "
                       "--from-file=credentials=<value: a file holding {\"host\": \""
                       f"{(get(v, 'infisical.url') or '').removesuffix('/api')}"
                       "\", \"client_id\": \"...\", \"client_secret\": \"...\"}>")})
    if get(v, "runtime.type") == "eks":
        # On EKS, Terraform declares both (hangar-infra stacks/40-clusters/bootstrap-secrets.tf): the values live in
        # Secrets Manager and are written through write-only arguments. Never kubectl-create them by hand.
        shapes = {"provider-infisical-creds": '{"client_id": "...", "client_secret": "..."} (Terraform adds the host)',
                  f"argocd-repo-creds-{get(v, 'scm.owner')}": '{"username": "...", "password": "..."}'}
        for s in secrets:
            s["create"] = (f"put {shapes.get(s['name'], 'the value')} in Secrets Manager (hangar-infra 35-bootstrap-secrets output "
                           f"secret_names), add {v['name']} to bootstrap_secrets in hangar-infra "
                           f"stacks/40-clusters/terraform.tfvars, then terraform apply in workspace {v['name']}")
    out["bootstrapSecrets"] = secrets
    hosts = ["argocd", "argocd-apps"]
    if get(v, "infisical.host"):
        hosts.append("infisical")
    if get(v, "components.glidepath"):
        hosts += ["tekton", "rekor"]
        if get(v, "gateway.fleetRoutes"):
            hosts += ["relay", "pac"]
    if get(v, "components.observability") and get(v, "observability.full"):
        hosts += ["grafana", "minio-console", "minio"]
    out["hostnames"] = [f"{h}.{v['domain']}" for h in hosts] if get(v, "components.gatewayRoutes") else []
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--cluster", required=True, help="the cluster's cluster.yaml")
    ap.add_argument("--out", help="the cluster repo directory to render into (default: cluster.yaml's directory)")
    ap.add_argument("--apron-root", default=ROOT)
    ap.add_argument("--print-values", action="store_true", help="print the resolved values as JSON and exit")
    ap.add_argument("--no-check", action="store_true", help="render even if apron check fails (tests only)")
    a = ap.parse_args()
    try:
        v = resolve(a.cluster, a.apron_root)
        if a.print_values:
            json.dump(cli_values(v), sys.stdout, indent=2, sort_keys=True)
            print()
            return 0
        if not a.no_check:
            from check import violations
            bad = violations(v, apron_root=a.apron_root)
            if bad:
                for b in bad:
                    print(f"error: {b}", file=sys.stderr)
                return 1
        if not a.no_check and get(v, "components.policy") and get(v, "components.towerAccessHub"):
            from glidepath_tasks import check as check_glidepath_tasks
            check_glidepath_tasks(v)
        out = a.out or os.path.dirname(os.path.abspath(a.cluster))
        files, added, changed, removed = render(v, out, a.apron_root)
    except (ApronError, OSError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    print(f"rendered {v['name']} ({v['profile']} on {get(v, 'runtime.type')}) into {out}: {len(files)} files, "
          f"{len(added)} added, {len(changed)} changed, {len(removed)} removed")
    for label, lst in (("added", added), ("changed", changed), ("removed", removed)):
        for rel in lst:
            print(f"  {label:8} {rel}")
    from check import warnings
    for w in warnings(v):
        print(f"warning: {w}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
