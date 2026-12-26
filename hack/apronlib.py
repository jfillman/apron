"""Shared helpers for Apron's render/check/new_cluster (Python stdlib only).

- A small YAML reader/writer for Apron's own config files (cluster.yaml, profiles/, runtimes/, versions.yaml, the
  fleet clusters.yaml): block maps and lists, flow lists/maps on one line, quoted and plain scalars, comments.
  It is not a general YAML parser and refuses what it does not understand (anchors, multi-line scalars, tags).
- Value resolution: versions.yaml < runtimes/<runtime>.yaml < profiles/<profile>.yaml < cluster.yaml, then derived
  values (domain, issuer, repo URLs, ...) that follow from the cluster's one name.
- A tiny condition language for templates/MANIFEST and `#@if` lines.
"""
import datetime
import fnmatch
import json
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


CLIENT_URL_KEYS = ("clearance.gate.agent.coreURL", "clearance.observe.coreURL", "clearance.observeAWS.apiURL", "clearance.observeAWS.coreURL",
                   "autopilot.gateway.clearanceCoreURL", "autopilot.gateway.clearanceApiURL", "glidepath.clearanceUrl")
CLIENT_CM_KEYS = ("clearance.observe.caConfigMap", "clearance.observeAWS.caConfigMap", "autopilot.gateway.clearanceCAConfigMap",
                  "glidepath.clearanceCAConfigMap", "clearance.slack.caConfigMap")


def client_setting_problem(key, val):
    """The problem with an optional Clearance-client setting (a URL in CLIENT_URL_KEYS, a ConfigMap name in CLIENT_CM_KEYS), or "".
    None and "" are unset. Shared by render.py and check.py, so check never parses a value render would refuse."""
    import urllib.parse
    if val is None or val == "":
        return ""
    if key in CLIENT_CM_KEYS:
        if isinstance(val, str) and len(val) <= 253 and re.fullmatch(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*", val):
            return ""
        return f"{key} is {val!r}: a ConfigMap name (a DNS subdomain), the cluster CA's ConfigMap in clearance-system (key ca.crt); unset for none"
    bad = f"{key} is {val!r}: an http(s) URL (a lowercase scheme, host, optional port and path) with no quote, backslash, space, @@ or a bad %-escape; unset for the default"
    if not isinstance(val, str) or "@@" in val or re.search(r"%(?![0-9A-Fa-f]{2})", val) or any(c in val for c in "'\"\\") or any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in val):
        return bad
    try:
        u = urllib.parse.urlsplit(val)
        u.port  # noqa: B018 - raises ValueError for a port that is not a number in range
    except ValueError:
        return bad
    if not val.startswith(("http://", "https://")) or not u.hostname or u.username is not None or u.password is not None or u.query or u.fragment:
        return bad
    return ""


class ApronError(Exception):
    pass


def parse_vkey(vkey):
    """A C2SP signed-note verifier key, `<name>+<8 hex>+<base64>`, as (name, key type byte), or raises ApronError.
    It checks the key's shape and that the hash is the one the note format derives from the name and the key, so a
    mistyped or truncated key is refused here, not by a witness at runtime. Type 0x01 is a log's Ed25519 key; type
    0x04 is a tlog-cosignature (witness) key, the form a witness policy lists."""
    import base64
    import hashlib
    m = re.fullmatch(r"([^\s+]+)\+([0-9a-f]{8})\+([A-Za-z0-9+/]+={0,2})", str(vkey))
    if not m:
        raise ApronError(f"{vkey!r} is not a verifier key (<name>+<8 hex>+<base64>)")
    name, h, b64 = m.groups()
    try:
        raw = base64.b64decode(b64, validate=True)
    except ValueError:
        raise ApronError(f"{vkey!r}: the key part is not base64")
    if len(raw) != 33:
        raise ApronError(f"{vkey!r}: an Ed25519 verifier key is a type byte and 32 bytes")
    if hashlib.sha256(name.encode() + b"\n" + raw).hexdigest()[:8] != h:
        raise ApronError(f"{vkey!r}: the key hash does not match its name and key")
    return name, raw[0]


# --- YAML subset reader ----------------------------------------------------------------------------------------------

def _strip_comment(line):
    q = None
    for i, c in enumerate(line):
        if q:
            if c == q:
                q = None
            continue
        if c in "\"'":
            q = c
        elif c == "#" and (i == 0 or line[i - 1] in " \t"):
            return line[:i].rstrip()
    return line.rstrip()


def _split_flow(s):
    parts, depth, q, cur = [], 0, None, ""
    for c in s:
        if q:
            cur += c
            if c == q:
                q = None
            continue
        if c in "\"'":
            q = c
        elif c in "[{":
            depth += 1
        elif c in "]}":
            depth -= 1
        elif c == "," and depth == 0:
            parts.append(cur.strip())
            cur = ""
            continue
        cur += c
    if cur.strip():
        parts.append(cur.strip())
    return parts


def _split_key(s):
    """'key: value' -> (key, value or None). Returns None if the line is not a mapping entry."""
    q = None
    for i, c in enumerate(s):
        if q:
            if c == q:
                q = None
            continue
        if c in "\"'" and i == 0:
            q = c
        elif c == ":" and (i + 1 == len(s) or s[i + 1] == " "):
            key = s[:i].strip()
            if len(key) >= 2 and key[0] == key[-1] and key[0] in "\"'":
                key = key[1:-1]
            rest = s[i + 1:].strip()
            return key, (rest if rest else None)
    return None


def scalar(s):
    s = s.strip()
    if s == "" or s in ("~", "null"):
        return None
    if s[0] == "[" and s[-1] == "]":
        return [scalar(p) for p in _split_flow(s[1:-1])]
    if s[0] == "{" and s[-1] == "}":
        d = {}
        for p in _split_flow(s[1:-1]):
            kv = _split_key(p)
            if kv is None:
                raise ApronError(f"cannot parse flow mapping entry {p!r}")
            if kv[0] in d:
                raise DuplicateKey(kv[0])
            d[kv[0]] = scalar(kv[1] or "")
        return d
    if s[0] == '"' and s[-1] == '"':
        return json.loads(s)
    if s[0] == "'" and s[-1] == "'":
        return s[1:-1].replace("''", "'")
    if s in ("true", "True"):
        return True
    if s in ("false", "False"):
        return False
    if re.fullmatch(r"-?[0-9]+", s):
        return int(s)
    if s[0] in "&*!|>":
        raise ApronError(f"unsupported YAML construct {s!r} (Apron's config files use plain YAML only)")
    return s


class DuplicateKey(ApronError):
    """A mapping names one key twice (the YAML spec forbids it; most parsers keep the last silently)."""

    def __init__(self, key):
        super().__init__(f"duplicate key '{key}'")
        self.key = key


def duplicate_key_message(name, key, first_line, second_line):
    return (f"{name}:{second_line}: duplicate key '{key}' (first set at line {first_line}, again at line {second_line}); "
            "YAML keeps only the last one, which silently drops the first: merge them into one")


def strict_safe_load(text, name="<string>"):
    """yaml.safe_load that refuses a duplicate mapping key at any depth, naming the file, the key and both line numbers (AW-4).
    For the readers that use PyYAML (Glidepath's values.yaml, the fleet file when ruamel.yaml is absent)."""
    import yaml

    class _Strict(yaml.SafeLoader):
        pass

    def check_node(loader, node, seen_nodes):
        """Refuse a duplicate key in this mapping node and in every mapping it merges (`<<:`), and a merge source that is not a
        mapping (or a list of mappings). PyYAML flattens merge sources without calling construct_mapping on them."""
        if id(node) in seen_nodes:
            return
        seen_nodes.add(id(node))
        seen = {}
        merge_line = None
        for knode, vnode in node.value:
            line = knode.start_mark.line + 1
            if knode.tag == "tag:yaml.org,2002:merge":
                if merge_line is not None:  # one `<<:` per mapping (several sources go in a list: <<: [*a, *b])
                    raise ApronError(duplicate_key_message(name, "<<", merge_line, line))
                merge_line = line
                sources = vnode.value if isinstance(vnode, yaml.SequenceNode) else [vnode]
                for src in sources:
                    if not isinstance(src, yaml.MappingNode):
                        raise ApronError(f"{name}:{line}: a merge key (<<) takes a mapping or a list of mappings")
                    check_node(loader, src, seen_nodes)
                continue
            key = loader.construct_object(knode, deep=True)
            if key in seen:
                raise ApronError(duplicate_key_message(name, key, seen[key], line))
            seen[key] = line

    def construct_mapping(loader, node, deep=False):
        check_node(loader, node, set())
        return yaml.SafeLoader.construct_mapping(loader, node, deep)

    _Strict.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, construct_mapping)
    return yaml.load(text, Loader=_Strict)


def load_yaml(path):
    with open(path) as f:
        return loads_yaml(f.read(), path)


def loads_yaml(text, name="<string>"):
    lines = []
    for n, raw in enumerate(text.split("\n"), 1):
        if raw.strip() in ("---", "..."):
            continue
        if "\t" in raw[: len(raw) - len(raw.lstrip())]:
            raise ApronError(f"{name}:{n}: tab indentation")
        s = _strip_comment(raw)
        if s.strip():
            lines.append((n, len(s) - len(s.lstrip(" ")), s.strip()))
    if not lines:
        return {}
    pos = [0]

    def parse(indent):
        n, ind, s = lines[pos[0]]
        if s.startswith("- ") or s == "-":
            return parse_list(ind)
        return parse_map(ind)

    def _scalar_at(text, n):
        try:
            return scalar(text)
        except DuplicateKey as e:
            raise ApronError(duplicate_key_message(name, e.key, n, n))

    def parse_map(indent):
        d = {}
        first_line = {}  # key -> the line that set it: a second one is refused (AW-4)
        while pos[0] < len(lines):
            n, ind, s = lines[pos[0]]
            if ind < indent:
                break
            if ind > indent:
                raise ApronError(f"{name}:{n}: unexpected indentation")
            if s.startswith("- "):
                break
            kv = _split_key(s)
            if kv is None:
                raise ApronError(f"{name}:{n}: expected 'key: value', got {s!r}")
            k, v = kv
            if k in first_line:
                raise ApronError(duplicate_key_message(name, k, first_line[k], n))
            first_line[k] = n
            pos[0] += 1
            if v is None:
                if pos[0] < len(lines) and (lines[pos[0]][1] > indent or
                                            (lines[pos[0]][1] == indent and lines[pos[0]][2].startswith("- "))):
                    d[k] = parse(lines[pos[0]][1])
                else:
                    d[k] = None
            else:
                d[k] = _scalar_at(v, n)
        return d

    def parse_list(indent):
        out = []
        while pos[0] < len(lines):
            n, ind, s = lines[pos[0]]
            if ind < indent or not (s.startswith("- ") or s == "-"):
                break
            if ind > indent:
                raise ApronError(f"{name}:{n}: unexpected indentation")
            item = s[1:].strip()
            if item == "":
                pos[0] += 1
                out.append(parse(lines[pos[0]][1]) if pos[0] < len(lines) and lines[pos[0]][1] > indent else None)
                continue
            kv = _split_key(item) if not item.startswith(("[", "{", '"', "'")) else None
            if kv is None:
                out.append(_scalar_at(item, n))
                pos[0] += 1
                continue
            # "- key: value" starts a mapping whose keys sit at indent+2
            lines[pos[0]] = (n, ind + 2, item)
            out.append(parse_map(ind + 2))
        return out

    result = parse(lines[0][1])
    if pos[0] != len(lines):
        n = lines[pos[0]][0]
        raise ApronError(f"{name}:{n}: could not parse from here")
    return result


# --- YAML subset writer ----------------------------------------------------------------------------------------------

_PLAIN = re.compile(r"^[A-Za-z0-9_./][A-Za-z0-9_./:@=+-]*$")


def _scalar_out(v):
    if v is None:
        return "null"
    if v is True:
        return "true"
    if v is False:
        return "false"
    if isinstance(v, int):
        return str(v)
    s = str(v)
    if _PLAIN.match(s) and s not in ("true", "false", "null", "yes", "no", "on", "off") \
            and not re.fullmatch(r"[0-9.eE+-]+", s) and ": " not in s:
        return s
    return json.dumps(s)


def dumps_yaml(obj, indent=0):
    pad = " " * indent
    out = []
    if isinstance(obj, dict):
        for k, v in obj.items():
            if isinstance(v, dict) and v:
                out.append(f"{pad}{k}:")
                out.append(dumps_yaml(v, indent + 2))
            elif isinstance(v, list) and v and any(isinstance(x, (dict, list)) for x in v):
                out.append(f"{pad}{k}:")
                out.append(dumps_yaml(v, indent + 2))
            elif isinstance(v, list):
                out.append(f"{pad}{k}: [{', '.join(_scalar_out(x) for x in v)}]")
            elif isinstance(v, dict):
                out.append(f"{pad}{k}: {{}}")
            else:
                out.append(f"{pad}{k}: {_scalar_out(v)}")
    elif isinstance(obj, list):
        for v in obj:
            if isinstance(v, dict) and v:
                sub = dumps_yaml(v, indent + 2).split("\n")
                out.append(f"{pad}- {sub[0].lstrip()}")
                out.extend(sub[1:])
            else:
                out.append(f"{pad}- {_scalar_out(v)}")
    return "\n".join(x for x in out if x != "")


# --- values ----------------------------------------------------------------------------------------------------------

def deep_merge(base, over):
    if not isinstance(base, dict) or not isinstance(over, dict):
        return over
    out = dict(base)
    for k, v in over.items():
        out[k] = deep_merge(base.get(k), v) if isinstance(v, dict) and isinstance(base.get(k), dict) else v
    return out


def _der_certificate_ok(der):
    """True when `der` is one well-formed DER SEQUENCE whose length covers every byte (the outer shape of an X.509
    certificate). A structural check, not a full parse: it rejects text, truncation and trailing bytes."""
    if len(der) < 4 or der[0] != 0x30:
        return False
    n = der[1]
    if n < 0x80:
        head, length = 2, n
    else:
        k = n & 0x7F
        if k == 0 or k > 4 or len(der) < 2 + k:
            return False
        head, length = 2 + k, int.from_bytes(der[2:2 + k], "big")
    return length > 0 and head + length == len(der)


def endpoint_problems(api_server, ca_data):
    """What is wrong with a fleet record's apiServer / caData (M-1), as a list of messages; empty when both are fine or absent.

    apiServer is an https URL with a host, a valid port if one is given, and no credentials, query or fragment. caData is
    the base64 of one or more PEM certificates, each holding a well-formed DER certificate body: a certificate is public,
    a key or token is a credential and a record carries none."""
    import base64
    import binascii
    import re
    from urllib.parse import urlparse
    out = []
    if api_server is not None:
        try:
            u = urlparse(str(api_server))
            host, _port = u.hostname, u.port  # .port raises ValueError for a non-numeric or out-of-range port
        except ValueError:
            u, host = None, None
        if u is None or u.scheme != "https" or not host:
            out.append("apiServer must be an https URL with a host and a valid port")
        elif u.username is not None or u.password is not None or u.query or u.fragment or "@" in u.netloc:
            out.append("apiServer must not carry credentials, a query or a fragment")
    if ca_data is not None:
        try:
            pem = base64.b64decode(str(ca_data), validate=True).decode("ascii")
        except (binascii.Error, UnicodeDecodeError, ValueError):
            pem = None
        blocks = re.findall(r"-----BEGIN CERTIFICATE-----([A-Za-z0-9+/=\s]*)-----END CERTIFICATE-----", pem or "")
        try:
            ders = [base64.b64decode("".join(b.split()), validate=True) for b in blocks]
        except (binascii.Error, ValueError):
            ders = []
        if pem is None or not ders or not all(_der_certificate_ok(d) for d in ders):
            out.append("caData must be the base64 of a PEM certificate")
        elif "PRIVATE KEY" in pem:
            out.append("caData holds a private key: a record carries no credential")
    return out


def get(d, dotted, default=None):
    cur = d
    for p in dotted.split("."):
        if not isinstance(cur, dict) or p not in cur:
            return default
        cur = cur[p]
    return cur


def set_dotted(d, dotted, value):
    parts = dotted.split(".")
    cur = d
    for p in parts[:-1]:
        if not isinstance(cur.get(p), dict):
            cur[p] = {}
        cur = cur[p]
    cur[parts[-1]] = value


def parse_set(items):
    """--set k=v pairs -> dict (values parsed as YAML scalars, so true/false/ints/[a, b] work)."""
    d = {}
    for it in items or []:
        if "=" not in it:
            raise ApronError(f"--set expects key=value, got {it!r}")
        k, v = it.split("=", 1)
        set_dotted(d, k.strip(), scalar(v))
    return d


# Lab-only networking: name/IP plumbing that exists because a lab (kiac on Apple `container`, kind on podman, LAN relays and
# ssh forwards, *.local names that are not in DNS) cannot resolve or route what a real network does. runtimes/kiac.yaml and
# kind.yaml set runtime.labNetworking: true; every other runtime (eks, existing, ...) is not a lab, and none of these keys
# may be set on it (hack/check.py refuses) nor rendered (hack/render.py blanks them; templates also test the flag).
# An EKS cluster's OIDC issuer (https://oidc.eks.<region>.amazonaws.com/id/<hex>): the one shape that says what serves its keys.
EKS_ISSUER = re.compile(r"^https://oidc\.eks\.[a-z0-9-]+\.amazonaws\.com/id/[0-9A-Fa-f]+$")

# AW-3: the one place an issuer becomes the URL of its key set. Every consumer (Clearance's foreignCluster.jwksURL, the
# Autopilot gateway's TOWER_JWKS_URL) reads this; none builds `<issuer>/...` itself (tests/cases/59-jwks-url.sh greps).
# The issuer type says what serves the keys:
#   eks        an EKS OIDC issuer: <issuer>/keys (its discovery jwks_uri; <issuer>/jwks.json answers 403)
#   oidc       an OIDC provider with a discovery document, Dex and others: <issuer>/keys, the jwks_uri Dex's document names.
#              Apron renders offline and does not fetch the document; a provider whose jwks_uri differs is `explicit`
#   kubeadm    an API server's own issuer: <issuer>/openid/v1/jwks
#   published  a public issuer the lab publishes by hand (hack/cluster-identity.sh publish): <issuer>/jwks.json
#   explicit   anything else: the URL must be given (tower.jwksUrl)
JWKS_PATHS = {"eks": "/keys", "oidc": "/keys", "kubeadm": "/openid/v1/jwks", "published": "/jwks.json"}
JWKS_TYPES = tuple(JWKS_PATHS) + ("explicit",)


CA_PEM = re.compile(r"-----BEGIN CERTIFICATE-----\n[A-Za-z0-9+/=\n]+\n-----END CERTIFICATE-----\n?")


def _pem_body_is_certificate(pem):
    """The base64 body of a one-block PEM decodes to a DER certificate (the same structure check as caData's), so a body
    such as `AAAA` is refused here and not by trust-manager once the Bundle is in the cluster."""
    import base64
    import binascii
    try:
        der = base64.b64decode("".join(pem.split("-----")[2].split()), validate=True)
    except (binascii.Error, ValueError, IndexError):
        return False
    return _der_certificate_ok(der)


def trusted_ca_problems(cas):
    """clusterCA.trustedCAs (SEC-7): other clusters' CA certificates, one PEM each, that this cluster's Bundle publishes beside
    its own CA. Returns the problems found (an empty list when it is unset or sound). Public certificates only: a PEM with
    anything but a single CERTIFICATE block (a private key above all) is refused."""
    if cas is None:
        return []
    if not isinstance(cas, list) or not cas:
        return ["clusterCA.trustedCAs is a list of PEM certificates (one CA certificate each), or unset"]
    out = []
    for i, pem in enumerate(cas):
        if not (isinstance(pem, str) and len(pem) <= 8192 and CA_PEM.fullmatch(pem.strip() + "\n") and _pem_body_is_certificate(pem)):
            out.append(f"clusterCA.trustedCAs[{i}] is one PEM CERTIFICATE block (the CA's public certificate, never a key)")
    if len(set(c.strip() for c in cas if isinstance(c, str))) != len(cas):
        out.append("clusterCA.trustedCAs lists a certificate twice")
    return out


def jwks_url(issuer, issuer_type=None, explicit=None, what="tower"):
    """The URL of an issuer's key set. An explicit URL always wins. Without one the type picks the path; with no type an
    EKS issuer is recognised by its shape and anything else is refused (a guessed path is how bug 13 got in: the gateway
    asked an EKS issuer for /jwks.json). Empty issuer: no key set, empty string."""
    issuer, issuer_type, explicit = str(issuer or "").strip(), str(issuer_type or "").strip(), str(explicit or "").strip()
    if not issuer and not explicit:
        return ""
    if explicit:
        if not re.match(r"^https?://[^\s]+$", explicit):
            raise ApronError(f"{what}.jwksUrl must be an http(s) URL (got {explicit!r})")
        return explicit
    if issuer_type and issuer_type not in JWKS_TYPES:
        raise ApronError(f"{what}.issuerType {issuer_type!r} is not one of {', '.join(JWKS_TYPES)}")
    if not issuer_type and EKS_ISSUER.match(issuer):
        issuer_type = "eks"
    if issuer_type == "explicit":
        raise ApronError(f"{what}.issuerType explicit needs {what}.jwksUrl")
    if not issuer_type:
        raise ApronError(f"{what}.issuer {issuer} is not an EKS issuer, so Apron cannot know where it serves its keys: "
                         f"set {what}.issuerType ({', '.join(JWKS_TYPES)}) or {what}.jwksUrl")
    return issuer.rstrip("/") + JWKS_PATHS[issuer_type]


LAB_ONLY_KEYS = ("tower.hostAliasIP", "fleet.hubAddress", "clearance.gate.hostAlias", "clearance.ledger.hostAlias",
                "clearance.slack.idp.hostAlias")


# AW-1: values the runtime file owns (runtimes/<type>.yaml). A cluster.yaml never sets them: they differ because of the
# runtime (EKS's EBS volumes and VPC CNI), not because of the cluster. `apron check` refuses one set by hand. The zone
# suffix is not here: which zone a cluster's CI nodes are in is the cluster's own fact (docs/eks-runtime.md).
RUNTIME_OWNED_KEYS = ("ci.coschedule", "ci.pinZone", "ci.workspaceFsGroup", "networkPolicy.ciliumEntity")
# Owned only by a runtime whose file states them (a lab hand-sets tower.issuerType; only eks fixes it): the key a cluster.yaml
# may not set on such a runtime. eks: the NLB's target type and ALPN policy, and the OIDC issuer type (AW-3's jwks_url then
# gives <issuer>/keys from the runtime file, not from a guess).
RUNTIME_OWNED_WHEN_STATED = ("traefik.loadBalancer.targetType", "traefik.loadBalancer.alpnPolicy", "tower.issuerType")


def runtime_owned_set(raw, runtime_file=None):
    """The runtime-owned keys a cluster.yaml sets (whatever the value): the raw file, before the layers merge in. The
    WHEN_STATED keys count only when runtime_file (the runtime's own yaml, as loaded) states them."""
    def present(d, dotted):  # key presence: an explicit `key: null`, or a parent that is not a mapping (`ci: null`), counts as set
        parts = dotted.split(".")
        for i, part in enumerate(parts):
            if not isinstance(d, dict) or part not in d:
                return False
            d = d[part]
            if i < len(parts) - 1 and not isinstance(d, dict):
                return True
        return True
    keys = list(RUNTIME_OWNED_KEYS) + [k for k in RUNTIME_OWNED_WHEN_STATED if runtime_file and present(runtime_file, k)]
    return [k for k in keys if present(raw, k)]


def lab_networking(v):
    return get(v, "runtime.labNetworking") is True


def runtime_name(cluster):
    r = cluster.get("runtime")
    return r.get("type") if isinstance(r, dict) else r


def layered(cluster, root=ROOT):
    """Merge Apron's defaults under cluster.yaml (cluster.yaml wins).

    cluster.yaml names its runtime as `runtime: {type: kind, ...overrides}` (a bare `runtime: kind` also works)."""
    cluster = dict(cluster)
    if isinstance(cluster.get("runtime"), str):
        cluster["runtime"] = {"type": cluster["runtime"]}
    names = {"profile": cluster.get("profile"), "runtime": runtime_name(cluster)}
    for k, n in names.items():
        if not n:
            raise ApronError(f"cluster.yaml: '{k}' is required" + (" (runtime.type: kiac, kind, existing or eks)"
                                                                   if k == "runtime" else " (dev, prod or platform)"))
    prof = os.path.join(root, "profiles", f"{names['profile']}.yaml")
    rt = os.path.join(root, "runtimes", f"{names['runtime']}.yaml")
    for p, what in ((prof, "profile"), (rt, "runtime")):
        if not os.path.exists(p):
            choices = sorted(f[:-5] for f in os.listdir(os.path.dirname(p)) if f.endswith(".yaml"))
            raise ApronError(f"unknown {what} '{names[what]}' (choose one of: {', '.join(choices)})")
    v = load_yaml(os.path.join(root, "versions.yaml"))
    v = deep_merge(v, load_yaml(rt))
    v = deep_merge(v, load_yaml(prof))
    return deep_merge(v, cluster)


def tenants_repo_url(tenants, scm_host, owner):
    """A cluster's tenants repository as a clone URL: `tenantsRepo` is a bare repository name under <scm.host>/<owner>, or a
    full https URL; ".git" is added when missing. "" when unset. The one rule behind @@TENANTS_REPO_URL@@ (the cluster's own
    cluster.yaml) and policyValidation.clusters (the fleet's records, fleet_tenants_repos)."""
    tenants = str(tenants or "").strip()
    if tenants and not tenants.startswith("https://"):
        tenants = f"https://{scm_host}/{owner}/{tenants}"
    if tenants and not tenants.endswith(".git"):
        tenants += ".git"
    return tenants


_REPO_NAME = re.compile(r"[A-Za-z0-9._-]+")
# A DNS name: labels of letters, digits and inner hyphens (RFC 1123), at most 63 characters each and 253 in all, an optional
# final dot. The one host pattern for check.py (host_port_problem, the fleet's scm.host) and a tenants repository URL's host.
HOSTNAME = re.compile(r"(?=.{1,253}$)[A-Za-z0-9]([-A-Za-z0-9]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([-A-Za-z0-9]{0,61}[A-Za-z0-9])?)*\.?")
_REPO_HTTPS = re.compile(r"https://([^/]+)/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+")


def tenants_repo_problem(raw, name):
    """None when a fleet record's tenantsRepo is a repository name or https://<host>/<owner>/<repo>, else what is wrong. Used by
    the render (fleet_tenants_repos) and by `apron check --fleet`, so both accept the same values."""
    raw = str(raw).strip()
    m = _REPO_HTTPS.fullmatch(raw)
    if _REPO_NAME.fullmatch(raw) or (m and HOSTNAME.fullmatch(m.group(1))):
        return None
    return f"tenantsRepo {raw!r} must be a repository name (e.g. gitops-{name}-tenants) or https://<host>/<owner>/<repo>"


def fleet_scm_host(fleet):
    """The host a bare `tenantsRepo` in the fleet's clusters.yaml lives on: the file's own `scm.host`, default github.com. Both
    the writer (`apron fleet add`) and the reader (the control plane's render) use this one value, never either cluster's own
    scm.host, so a record means the same repository to both whatever host each cluster's repos are on. A host that is not a DNS
    name (HOSTNAME) is an ApronError: `apron render` runs check.py without the fleet file, so this is what keeps a malformed
    host out of the control plane's policyValidation.clusters and out of a record `apron fleet add` writes."""
    problem = fleet_scm_host_problem(fleet)
    if problem:
        raise ApronError(f"clusters.yaml: {problem}")
    return str(get(fleet or {}, "scm.host") or "github.com")


def fleet_scm_host_problem(fleet):
    """None when the fleet file's scm.host is absent (github.com) or a DNS name, else what is wrong (check.py and fleet_scm_host)."""
    host = get(fleet or {}, "scm.host")
    if host is not None and not HOSTNAME.fullmatch(str(host)):
        return f"scm.host {host!r} must be a host name (the host a bare tenantsRepo is under; default github.com)"
    return None


def fleet_tenants_repo(v, fleet_host="github.com"):
    """The `tenantsRepo` `apron fleet add` writes on a cluster's record, from its resolved values: the bare repository name
    only when the tenants repository is under <fleet_host>/<scm.owner> (fleet_scm_host; the owner is the fleet's, which fleet
    add enforces), exactly what fleet_tenants_repos resolves a bare name to; else the full https URL, so a repository under
    another owner or another host is rebuilt exactly by tenants_repo_url. "" when unset."""
    url = tenants_repo_url(v.get("tenantsRepo"), get(v, "scm.host"), get(v, "scm.owner")).rstrip("/")
    if not url:
        return ""
    base = url[:-4] if url.endswith(".git") else url
    prefix = f"https://{fleet_host}/{get(v, 'scm.owner')}/"
    rest = base[len(prefix):] if base.lower().startswith(prefix.lower()) else ""
    return rest if rest and "/" not in rest else base


def derive(v):
    """Fill every value that follows from the name plus the explicit inputs. Never overrides an explicit value."""
    v = json.loads(json.dumps(v))
    name = v.get("name") or ""

    def default(key, value):
        if get(v, key) in (None, ""):
            set_dotted(v, key, value)

    # `.local` names are lab-only (they are in no DNS): only a lab runtime gets them by default. Any other runtime must be
    # given real names (domain, fleet.hubDomain, tower.domain: hack/check.py says which are missing).
    lab = lab_networking(v)
    default("domain", f"{name}.local" if lab else "")
    default("issuerBase", "hangarplatform.dev")
    default("issuer", f"https://{v['issuerBase']}/oidc/{name}")
    default("scm.host", "github.com")
    default("registry.host", "ghcr.io")
    default("registry.owner", get(v, "scm.owner"))
    repo = v.get("repoURL") or ""
    if not v.get("tenantsRepo") and repo:
        base = repo[:-4] if repo.endswith(".git") else repo
        v["tenantsRepo"] = base.rsplit("/", 1)[-1] + "-tenants"
    tenants = tenants_repo_url(v.get("tenantsRepo"), get(v, "scm.host"), get(v, "scm.owner"))
    v["tenantsRepoURL"] = tenants
    v["tenantsRepoName"] = tenants.rsplit("/", 1)[-1][:-4] if tenants else ""
    roles = v.get("roles") or []
    v["isControlPlane"] = "control-plane" in roles
    # The fleet's hub: the control-plane cluster, whose repo carries clusters.yaml.
    if v["isControlPlane"]:
        default("fleet.hub", name)
        default("fleet.repoURL", repo)
    default("fleet.hubDomain", f"{get(v, 'fleet.hub')}.local" if lab and get(v, "fleet.hub") else "")
    default("fleet.hubAddress", "")
    # Infisical: the host runs it; consumers reach the host's NodePort.
    if get(v, "infisical.host") and v["domain"]:
        default("infisical.url", f"http://{v['domain']}:{get(v, 'infisical.nodePort')}/api")
    elif get(v, "fleet.hubDomain"):
        default("infisical.url", f"http://{get(v, 'fleet.hubDomain')}:{get(v, 'infisical.nodePort')}/api")
    # Tower (Backstage) runs as an Airframe app on some cluster; the hub trusts that cluster's issuer.
    if get(v, "tower.cluster"):
        # The default issuer is the lab's published one (hack/cluster-identity.sh publish), whose keys are <issuer>/jwks.json;
        # an issuer set by hand says its own type (tower.issuerType) or URL (tower.jwksUrl), or is an EKS issuer by shape.
        if not get(v, "tower.issuer"):
            default("tower.issuerType", "published")
        default("tower.issuer", f"https://{v['issuerBase']}/oidc/{get(v, 'tower.cluster')}")
        # The one audience of Tower's remote-cluster token (M-2), the same on every cluster Tower reads.
        if get(v, "tower.audience") is None:  # an explicit empty or non-string value is left for apron check to refuse
            set_dotted(v, "tower.audience", "hangar-tower")
        if lab:
            default("tower.domain", f"{get(v, 'tower.cluster')}.local")
    default("tower.namespace", f"app-backstage-{get(v, 'tower.env') or 'prod'}")
    if get(v, "tower.domain"):
        default("tower.baseUrl", f"http://backstage.{get(v, 'tower.domain')}")
    clearance_https_defaults(v)
    autopilot_gateway_defaults(v)
    set_dotted(v, "glidepath.oidcJwksCA", glidepath_oidc_jwks_ca(v))
    # 55-clearance names the group directory's settings directory.backstage.* from chart 0.72.0 on; an older chart knows only backstage.*.
    m = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)", str(get(v, "versions.clearance.chart") or ""))
    v["clearanceOldDirectoryValues"] = bool(m) and tuple(int(x) for x in m.groups()) < (0, 72, 0)
    return v


CLUSTER_CA_CONFIGMAP = "hangar-cluster-ca"


# The Go gateway's own principal: the ServiceAccount autopilot-system/autopilot-gateway (gateway-go.yaml serviceAccountName; the
# Clearance provider's principal).
AUTOPILOT_GATEWAY_PRINCIPAL = "autopilot-system/autopilot-gateway"
SESSION_READERS_MIN_CHART = (0, 76, 0)   # the first clearance chart with api.sessionReaders (GW-6, clearance v0.76.0)


def _chart_tuple(s):
    m = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)", str(s or ""))
    return tuple(int(x) for x in m.groups()) if m else (0, 0, 0)


# The first Glidepath release tag whose chart has api.oidc.jwksCAConfigMap (glidepath#382, on main as a4ee364). No tag has it yet: set this
# to (major, minor, patch) when one ships, and a pin at or after it also enables the https key URL.
GLIDEPATH_OIDC_JWKS_CA_MIN = None


def glidepath_oidc_jwks_ca(v):
    """Whether glidepath-api reads people-dex's keys over https on the cluster CA (glidepath.oidcJwksCA, derived; render and check share it).
    True only with autopilot.people, components.gatewayRoutes, autopilot.peopleTls and peopleTlsClusterCA, and a versions.glidepath whose chart
    has api.oidc.jwksCAConfigMap: `main`, or a tag at or after GLIDEPATH_OIDC_JWKS_CA_MIN. An older chart ignores the key and would get the
    https URL without the CA."""
    if not (get(v, "autopilot.people") and get(v, "components.gatewayRoutes") and get(v, "autopilot.peopleTls") and get(v, "autopilot.peopleTlsClusterCA")):
        return False
    ref = str(get(v, "versions.glidepath") or "")
    if ref == "main":
        return True
    return GLIDEPATH_OIDC_JWKS_CA_MIN is not None and re.fullmatch(r"v?\d+\.\d+\.\d+", ref) is not None and _chart_tuple(ref) >= GLIDEPATH_OIDC_JWKS_CA_MIN


def in_cluster_clearance_https(url):
    """The host of an https URL that names the in-cluster Clearance core or API (the chart's certificate names them as <name>,
    <name>.<ns>, <name>.<ns>.svc and <name>.<ns>.svc.cluster.local), else "". Shared by derive and apron check."""
    import urllib.parse
    url = str(url or "")
    if not url.lower().startswith("https://"):
        return ""
    try:
        host = (urllib.parse.urlparse(url).hostname or "").rstrip(".")
    except ValueError:
        return ""
    if host.endswith((".svc", ".svc.cluster.local")) or re.fullmatch(r"clearance-(core|api)(\.[a-z0-9-]+)?", host):
        return host
    return ""


def autopilot_gateway_defaults(v):
    """The one place the Autopilot gateway's defaults live; derive() calls it, so render, MANIFEST and check see the same values.
    With components.autopilot: implementation is go unless cluster.yaml says otherwise, and Go's migrate Job is on (serve and api
    refuse to start until it has made their indexes). The Go image is Apron's own pin (versions.autopilot.gatewayGo) wherever it is
    rendered, and only when cluster.yaml names neither tag nor digest: half a pin is refused by check, never completed."""
    if not get(v, "components.autopilot"):
        return
    gw = "autopilot.gateway"
    if get(v, f"{gw}.implementation") in (None, ""):
        set_dotted(v, f"{gw}.implementation", "go")
    is_go = get(v, f"{gw}.implementation") == "go"
    if is_go and get(v, f"{gw}.go.migrateJob") is None:
        set_dotted(v, f"{gw}.go.migrateJob", True)
    if (is_go or get(v, f"{gw}.go.migrateJob")) and not get(v, f"{gw}.go.tag") and not get(v, f"{gw}.go.digest"):
        for k in ("tag", "digest"):
            if get(v, f"versions.autopilot.gatewayGo.{k}"):
                set_dotted(v, f"{gw}.go.{k}", get(v, f"versions.autopilot.gatewayGo.{k}"))


def clearance_https_defaults(v):
    """SEC-3c (A-26): the one place Apron's https defaults for Clearance live; derive() calls it, so render and check see the same
    values. With components.clearance and components.certManager on, trust-manager and the cluster CA default on, and (when the
    cluster CA is on and every Clearance chart in use has the https values) clearance.tls.enabled, the in-cluster https core and
    API URLs, and each client's CA ConfigMap (hangar-cluster-ca) default. Only unset keys (absent or null) are filled: an explicit
    value in cluster.yaml, false and http URLs included, always wins. SEC-11 (A-28): with Autopilot (the gateway and read API,
    which trust the CA through CLEARANCE_CA_FILE, autopilot SEC-9) and Glidepath (the catalog's agentGates.clearanceUrl and
    clearanceCAConfigMap, glidepath SEC-10) the same rule applies: https 8443 URLs and hangar-cluster-ca."""
    on = lambda k: bool(get(v, k))  # noqa: E731

    def default(key, value):
        if get(v, key) is None:  # an explicit "" is the cluster's own choice (the restore value), so it stays
            set_dotted(v, key, value)

    # SEC-4: function-dex v0.1.13 and later need the cluster CA for Dex's mutual-TLS admin API, so components.dex with cert-manager defaults it on too
    # (an explicit components.clusterCA: false is refused by check.py, not overridden).
    if not (on("components.certManager") and (on("components.clearance") or on("components.dex"))):
        return
    if get(v, "components.trustManager") is None and get(v, "versions.trustManager.chart") and get(v, "versions.trustManager.imageDigest"):
        set_dotted(v, "components.trustManager", True)
    if get(v, "components.clusterCA") is None and on("components.trustManager"):
        set_dotted(v, "components.clusterCA", True)
    if not (on("components.clearance") and on("components.trustManager") and on("components.clusterCA")):
        return
    gate_on = on("clearance.gate.enabled")
    agent_on = gate_on and bool(get(v, "clearance.gate.agent")) and (get(v, "zone") == "upper" or on("clearance.gate.lowerZone"))
    # Every chart a client runs must know the https values (an older chart ignores them): else the cluster keeps plain http.
    need = [("versions.clearance.chart", (0, 54, 0), True),
            ("versions.clearance.argocdAgentChart", (0, 54, 0), agent_on),
            ("versions.clearance.observeK8sChart", (0, 66, 0), on("clearance.observe.enabled")),
            ("versions.clearance.observeAWSChart", (0, 66, 0), on("clearance.observeAWS.enabled"))]
    if any(used and _chart_tuple(get(v, key)) < least for key, least, used in need):
        return
    default("clearance.tls.enabled", True)
    # SEC-3a step 7 prep: clearance-slack trusts the cluster CA (chart slack.tls.caConfigMap, clearance v0.68.0+). While plainHttp is
    # true the CA is mounted but unused (slack's URLs stay http), so defaulting it early changes nothing but the mount.
    if on("clearance.slack.enabled") and on("clearance.tls.enabled") and _chart_tuple(get(v, "versions.clearance.chart")) >= SLACK_TLS_MIN_CHART:
        default("clearance.slack.caConfigMap", CLUSTER_CA_CONFIGMAP)
    if not on("clearance.tls.enabled") or on("clearance.gate.hostAlias"):
        return
    ns = get(v, "clearance.namespace") or "clearance-system"
    core, api = f"https://clearance-core.{ns}.svc:8443", f"https://clearance-api.{ns}.svc:8443"
    ca = CLUSTER_CA_CONFIGMAP
    default("clearance.gate.url", core)
    gate_https = bool(in_cluster_clearance_https(get(v, "clearance.gate.url")))
    if on("clearance.observeAWS.enabled"):
        default("clearance.observeAWS.apiURL", api)
    agent_https = agent_on and any(in_cluster_clearance_https(get(v, k)) for k in ("clearance.gate.agent.coreURL", "clearance.gate.agent.apiURL"))
    if (gate_on or on("clearance.targets.enabled")) and (gate_https or agent_https):
        default("clearance.gate.caConfigMap", ca)
    if gate_on and gate_https:
        default("clearance.gate.waitCAConfigMap", ca)
        if get(v, "clearance.gate.waitCAInject") is None and get(v, "clearance.gate.waitCAConfigMap"):
            set_dotted(v, "clearance.gate.waitCAInject", True)
    if on("components.autopilot"):
        default("autopilot.gateway.clearanceCoreURL", core)
        default("autopilot.gateway.clearanceApiURL", api)
        default("autopilot.gateway.clearanceCAConfigMap", ca)
    if on("components.glidepath"):
        default("glidepath.clearanceUrl", core)
        default("glidepath.clearanceCAConfigMap", ca)
    if on("clearance.observe.enabled") and in_cluster_clearance_https(get(v, "clearance.observe.coreURL") or get(v, "clearance.gate.url")):
        default("clearance.observe.caConfigMap", ca)
    if on("clearance.observeAWS.enabled") and any(in_cluster_clearance_https(x) for x in (
            get(v, "clearance.observeAWS.coreURL") or get(v, "clearance.gate.url"), get(v, "clearance.observeAWS.apiURL"))):
        default("clearance.observeAWS.caConfigMap", ca)


OLD_PROVENANCE_KEY = "gitopsPipelineProvenance"   # the name glidepath.gitopsRepoProvenance had in its first release
NEW_PROVENANCE_KEY = "gitopsRepoProvenance"


def fold_legacy_provenance(raw, v):
    """cluster.yaml may still set glidepath.gitopsPipelineProvenance: alone it is used (with a warning on stderr), next to
    glidepath.gitopsRepoProvenance with a different value it is an error. Only cluster.yaml counts, not Apron's defaults."""
    rg = raw.get("glidepath") if isinstance(raw, dict) else None
    if not isinstance(rg, dict) or OLD_PROVENANCE_KEY not in rg:
        return v
    old = rg[OLD_PROVENANCE_KEY]
    if NEW_PROVENANCE_KEY in rg:
        new = rg[NEW_PROVENANCE_KEY]
        if (old or None) != (new or None):
            raise ApronError(f"glidepath.{OLD_PROVENANCE_KEY} is {old!r} but glidepath.{NEW_PROVENANCE_KEY} is {new!r}: "
                             f"they are the same setting, so set only glidepath.{NEW_PROVENANCE_KEY}")
    else:
        print(f"warning: glidepath.{OLD_PROVENANCE_KEY} is deprecated, rename it to glidepath.{NEW_PROVENANCE_KEY} "
              "(the old name is still read)", file=sys.stderr)
    g = v.setdefault("glidepath", {})
    g.pop(OLD_PROVENANCE_KEY, None)
    g[NEW_PROVENANCE_KEY] = old if NEW_PROVENANCE_KEY not in rg else rg[NEW_PROVENANCE_KEY]
    return v


# AW-7: the other clusters the core trusts, from the fleet's clusters.yaml (docs/clusters-file.md, "Clearance"). A record that
# carries `clearance: {gate: true}` runs the Argo CD gate, so the core must authenticate its identities: the plugin on the
# repo-server and the agent. The PreSync wait Job has no account of its own: it runs as the destination namespace's `default`
# (the CMP sets no serviceAccountName and the admission policy refuses one; clearance providers/argocd/cmp/job.go), so it is
# trusted only in the namespaces the record lists in `clearance.waitNamespaces` (literal names, no globs), as `<ns>/default`.
# Authentication only: a principal is authorized by the core's verifier/provider lists, which these are in none of.
# `clearance.serviceAccounts` on the record
# replaces that default list for one cluster; `clearance.issuerType` / `clearance.jwksUrl` say where a non-EKS issuer serves
# its keys (the AW-3 helper). Nothing here is written by hand per cluster: a cluster added to the fleet with the gate flag adds its entry.
GATE_FOREIGN_SERVICE_ACCOUNTS = ("argocd-apps/argocd-apps-repo-server", "clearance-system/clearance-argocd-agent")
FOREIGN_CLUSTERS_MIN_CHART = (0, 58, 0)   # the first clearance chart with foreignClusters (clearance v0.58.0)


def fleet_foreign_clusters(v, fleet_path):
    """The foreignClusters entries (`{cluster, issuer, jwksURL, serviceAccounts}`) the fleet's records give the core on this
    cluster, other than the cluster itself and Tower's (which has its own keys). Only a cluster that runs the core reads them, and
    only a record with `clearance.gate: true` (or its own `clearance.serviceAccounts`) is trusted. Empty without a fleet file."""
    if not get(v, "components.clearance") or not fleet_path or not os.path.exists(fleet_path):
        return []
    out, seen = [], {}
    for rec in (load_yaml(fleet_path).get("clusters") or []):
        name, c = str(rec.get("name") or ""), rec.get("clearance") or {}
        if not name or name == v.get("name") or not isinstance(c, dict):
            continue
        sas = c.get("serviceAccounts")
        if not c.get("gate") and not sas:
            continue
        what = f"fleet record {name}"
        issuer = str(rec.get("serviceAccountIssuer") or "")
        if not issuer.startswith("https://"):
            raise ApronError(f"{what}: clearance.gate needs serviceAccountIssuer, an https URL (the core trusts that issuer's tokens)")
        if sas is not None and (not isinstance(sas, list) or not sas or not all(re.fullmatch(r"[^\s/]+/[^\s/]+", str(x)) for x in sas)):
            raise ApronError(f"{what}: clearance.serviceAccounts is a list of <namespace>/<name> globs")
        for key, label in ((issuer, "issuer"), (name, "name")):
            if key in seen.get(label, ()):
                raise ApronError(f"{what}: two fleet records share {label} {key!r}: the core refuses a repeated one")
            seen.setdefault(label, set()).add(key)
        wait = c.get("waitNamespaces") or []
        if not isinstance(wait, list) or not all(re.fullmatch(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?", str(x)) for x in wait):
            raise ApronError(f"{what}: clearance.waitNamespaces is a list of namespace names (no globs): the wait Job runs as that namespace's default account")
        out.append({"cluster": name, "issuer": issuer,
                    "jwksURL": jwks_url(issuer, c.get("issuerType"), c.get("jwksUrl"), what + " clearance"),
                    "serviceAccounts": [str(x) for x in (sas or GATE_FOREIGN_SERVICE_ACCOUNTS)] + [f"{x}/default" for x in wait]})
    return out


# glidepath#321: the broker's /policy-bundle returns each environment's tenants/<app>/<env>/identity.yaml, read from the
# destination cluster's tenants repository, so the clearance gate renders the tree that cluster's Argo CD deploys. The broker
# finds that repository through glidepath-control-plane policyValidation.clusters.<cluster>.tenantsRepoURL and has, by
# Glidepath's rule, no derived default: a tenants repository is named when Apron builds the cluster. So the control plane's
# values carry one entry per other cluster in the fleet, from that cluster's own record (`tenantsRepo`, which `apron fleet add`
# copies from the cluster's cluster.yaml, the value behind its @@TENANTS_REPO_URL@@). A record without one is refused: the
# gate for that cluster would fail closed on every release.


def fleet_tenants_repos(v, fleet_path):
    """{cluster: {"tenantsRepoURL": url}} for every record of the fleet's clusters.yaml other than this cluster's and the control
    plane's, read only on the control plane with Glidepath. Empty without a fleet file. A record with no tenantsRepo, or one
    that is neither a repository name nor an https URL, is an ApronError naming the record."""
    if not v.get("isControlPlane") or not get(v, "components.glidepath") or not fleet_path or not os.path.exists(fleet_path):
        return {}
    fleet = load_yaml(fleet_path) or {}
    owner = get(fleet, "scm.owner") or get(v, "scm.owner")
    out = {}
    for rec in (fleet.get("clusters") or []):
        if not isinstance(rec, dict):
            continue
        name = str(rec.get("name") or "")
        if not name or name == v.get("name") or "control-plane" in (rec.get("roles") or []):
            continue
        raw = rec.get("tenantsRepo")
        what = f"fleet record {name} (clusters.yaml)"
        if raw in (None, ""):
            raise ApronError(f"{what}: tenantsRepo is required on every record except the control plane's: the Glidepath broker reads "
                             f"that cluster's tenants repository (policyValidation.clusters.{name}.tenantsRepoURL) for its Clearance gate "
                             f"and has no default, so the gate fails closed without it. Run `apron fleet add --from <{name}'s cluster repo>` "
                             f"or set tenantsRepo: <repository name> on the record")
        raw = str(raw).strip()
        problem = tenants_repo_problem(raw, name)
        if problem:
            raise ApronError(f"{what}: {problem}")
        out[name] = {"tenantsRepoURL": tenants_repo_url(raw, fleet_scm_host(fleet), owner)}
    return out


def resolve(cluster_path, root=ROOT):
    raw = load_yaml(cluster_path)
    v = fold_legacy_provenance(raw, derive(layered(raw, root)))
    rt_name = runtime_name(raw)
    rt_file = os.path.join(root, "runtimes", f"{rt_name}.yaml")
    v["_runtimeOwnedSet"] = runtime_owned_set(raw, load_yaml(rt_file) if rt_name and os.path.exists(rt_file) else None)  # for apron check; dropped from the CLI's values
    # The fleet file beside cluster.yaml (the hub's repo carries it). Derived, never set in cluster.yaml.
    fleet_path = os.path.join(os.path.dirname(os.path.abspath(cluster_path)), "clusters.yaml")
    v["fleetForeignClusters"] = fleet_foreign_clusters(v, fleet_path)
    v["fleetTenantsRepos"] = fleet_tenants_repos(v, fleet_path)
    return v


# --- conditions ------------------------------------------------------------------------------------------------------

_EXPR_TOKEN = re.compile(r"\s*(==|!=|\(|\)|'[^']*'|[A-Za-z_][A-Za-z0-9_.-]*|[0-9]+)")


def evaluate(expr, values):
    """`a.b`, `not x`, `a and b`, `a or b`, `x == 'y'`, `x != 'y'`, parentheses. Missing keys are falsy/None."""
    toks, pos = [], 0
    while pos < len(expr):
        m = _EXPR_TOKEN.match(expr, pos)
        if not m:
            raise ApronError(f"bad condition {expr!r}")
        toks.append(m.group(1))
        pos = m.end()
        while pos < len(expr) and expr[pos] == " ":
            pos += 1
    out = []
    for t in toks:
        if t in ("and", "or", "not", "(", ")", "==", "!="):
            out.append(t)
        elif t.startswith("'"):
            out.append(repr(t[1:-1]))
        elif t in ("true", "false"):
            out.append("True" if t == "true" else "False")
        elif t.isdigit():
            out.append(t)
        else:
            out.append(repr(get(values, t)))
    try:
        return bool(eval(" ".join(out), {"__builtins__": {}}, {}))
    except Exception as e:
        raise ApronError(f"bad condition {expr!r}: {e}")


def die(msg, code=1):
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(code)


# ---- The Vanta test double (clearance.vantaMock.*; docs/clearance-vanta-mock.md) ----
VANTA_MOCK_MIN_CHART = (0, 59, 0)   # the first clearance chart with grc.vanta.caSecret (the release that ships clearance-vanta-mock)
_VANTA_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$")


def _https_origin(x):
    """True for an https origin with a real host, an optional valid port, and nothing else (no path, query, credentials, spaces)."""
    import urllib.parse
    if not isinstance(x, str) or x != x.strip() or any(c.isspace() for c in x):
        return False
    try:
        u = urllib.parse.urlparse(x)
        _ = u.port  # raises ValueError for a non-numeric or out-of-range port
    except ValueError:
        return False
    return (u.scheme == "https" and bool(u.hostname) and u.path in ("", "/") and not (u.params or u.query or u.fragment or u.username or u.password)
            and x.count("://") == 1 and re.fullmatch(r"https://[A-Za-z0-9.-]+(:[0-9]{1,5})?/?", x) is not None)


def clearance_vanta_mock_problems(v):
    """Everything wrong with clearance.vantaMock.* in the resolved values `v`, as messages ([] when off or fine). Used by `apron
    check` and by the renderer. The double is for test clusters: an upper-zone (prod) cluster is refused."""
    out = []
    add = out.append
    m = get(v, "clearance.vantaMock")
    if m is None:
        return out
    if not isinstance(m, dict):
        return ["clearance.vantaMock must be a map (enabled, clientId, evidenceResourceId, ...)"]
    en = m.get("enabled")
    if en is not None and not isinstance(en, bool):
        add("clearance.vantaMock.enabled must be true or false")
    if en is not True:
        return out
    k = "clearance.vantaMock"
    if get(v, "zone", "") == "upper":
        add(f"{k}.enabled is refused on an upper-zone (prod) cluster: it is a test double of Vanta, not Vanta, and a push to it is no evidence")
    if get(v, "components.clearance") is not True:
        add(f"{k}.enabled needs components.clearance: clearance-grc runs from the clearance chart, beside the core and clearance-api")
    if get(v, "components.certManager") is not True:
        add(f"{k}.enabled needs components.certManager: the double serves https from a cert-manager certificate and clearance-grc does not relax its https rule")
    if get(v, "components.externalSecrets") is not True:
        add(f"{k}.enabled needs components.externalSecrets: the client secret reaches both the double and clearance-grc through ExternalSecrets")
    chart = str(get(v, "versions.clearance.chart", "") or "")
    try:
        have = tuple(int(x) for x in chart.split("."))
    except ValueError:
        have = ()
    if have < VANTA_MOCK_MIN_CHART:
        add(f"{k}.enabled needs versions.clearance.chart {'.'.join(map(str, VANTA_MOCK_MIN_CHART))} or later (first chart with grc.vanta.caSecret; "
            f"this cluster pins {chart or 'nothing'}): bump it together with versions.clearance.imageDigest")
    for key, what in (("grcImageDigest", "ghcr.io/<owner>/clearance-grc"), ("vantaMockImageDigest", "ghcr.io/<owner>/clearance-vanta-mock")):
        if not re.fullmatch(r"sha256:[0-9a-f]{64}", str(get(v, f"versions.clearance.{key}", "") or "")):
            add(f"{k}.enabled needs versions.clearance.{key} ({what}, the index digest, sha256:<64 hex>)")
    for key in ("clientId", "evidenceResourceId", "reportResourceId"):
        if not isinstance(m.get(key), str) or not _VANTA_ID.match(m.get(key)):
            add(f"{k}.{key} is required: letters, digits, . _ - only (it is an id the double accepts and clearance-grc sends, not a secret)")
    envs = m.get("envs")
    if not (isinstance(envs, list) and envs and all(isinstance(e, str) and e for e in envs)):
        add(f"{k}.envs is required: the Clearance environments whose changes are pushed (the chart's grc.envs), e.g. [dev]")
    lb = m.get("linkBase")
    if lb not in (None, "") and not _https_origin(lb):
        add(f"{k}.linkBase must be an https origin with no path (the Clearance UI an evidence item links back to), e.g. https://clearance.example.com")
    if lb in (None, "") and get(v, "gateway.scheme", "") != "https":
        add(f"{k}.linkBase is required unless gateway.scheme is https: the link back is https://clearance.<domain>")
    return out


# ---- Clearance Slack (clearance.slack.*; README "Clearance Slack", docs/clearance-slack.md) ----
SLACK_MIN_CHART = (0, 47, 1)   # the first clearance chart with slack.* (clearance v0.47.1)
SLACK_TLS_MIN_CHART = (0, 68, 0)   # the first clearance chart with slack.tls.caConfigMap (CF-15, clearance v0.68.0)
SLACK_CA_MIN_CHART = (0, 71, 0)   # the first clearance chart with slack.extraVolumes/extraVolumeMounts/extraEnv (CF-22)
_SLACK_CHANNEL = re.compile(r"^[CG][A-Z0-9]{8,}$")
_SLACK_ROUTE_MAPS = ("groups", "apps", "scopes")
_SLACK_ROUTE_ONES = ("default", "security", "ops")


def clearance_slack_url(v):
    """(scheme, host) of clearance.slack.publicUrl, or ("", "") when it is not an https origin."""
    import urllib.parse
    raw = get(v, "clearance.slack.publicUrl", "") or ""
    try:
        u = urllib.parse.urlparse(str(raw))
        bad = u.scheme != "https" or not u.hostname or "." not in u.hostname or u.path not in ("", "/") or u.query or u.fragment \
            or u.username or u.port
    except ValueError:  # a non-numeric or out-of-range port
        return "", ""
    if bad:
        return "", ""
    return u.scheme, u.hostname


# An Infisical secret name (argocd.webhook.secretRef.key): letters, digits, '-', '_' and '.', starting with a letter or digit.
INFISICAL_KEY = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]*")


def argocd_webhook_problems(v):
    """Everything wrong with argocd.webhook.* in the resolved values `v` (docs/control-plane-tuning.md, "GitHub webhook"), as
    messages ([] when off or fine). Used by `apron check` and by the renderer, so a cluster that does not pass never renders a
    webhook route without the secret that signs its deliveries, or a secret without a host."""
    out = []
    add = out.append
    w = get(v, "argocd.webhook")
    if w is None:
        return out
    k = "argocd.webhook"
    if not isinstance(w, dict):
        return [f"{k} must be a map (enabled, host, secretRef.key)"]
    en = w.get("enabled")
    if en is not None and not isinstance(en, bool):
        add(f"{k}.enabled must be true or false")
    if en is not True:
        return out
    host = w.get("host")
    if not isinstance(host, str) or not host:
        add(f"{k}.enabled needs {k}.host: the host name GitHub posts to, e.g. argocd-webhook.example.com")
    elif not HOSTNAME.fullmatch(host) or host.endswith(".") or "." not in host or host != host.lower():
        add(f"{k}.host is {host!r}: a fully qualified host name in lower case with no scheme, port or path (an HTTPRoute's "
            "hostnames are lower case), e.g. argocd-webhook.example.com")
    ref = w.get("secretRef")
    key = ref.get("key") if isinstance(ref, dict) else None
    if ref is not None and not isinstance(ref, dict):
        add(f"{k}.secretRef must be a map (key)")
    elif not isinstance(key, str) or not key:
        add(f"{k}.enabled needs {k}.secretRef.key: the Infisical secret holding the GitHub webhook's secret")
    elif not INFISICAL_KEY.fullmatch(key):
        add(f"{k}.secretRef.key is {key!r}: an Infisical secret name (letters, digits, '-', '_' and '.')")
    if get(v, "components.gatewayRoutes") is not True:
        add(f"{k}.enabled needs components.gatewayRoutes: GitHub reaches both instances through the Gateway")
    return out


def argocd_exclude_runs_problems(v):
    """What is wrong with argocd.excludePipelineRuns in the resolved values `v` (docs/control-plane-tuning.md, "Pipeline runs"),
    as messages ([] when unset or fine). Used by `apron check` and by the renderer: the templates only ask whether the value is
    true-ish, so a text such as "no" would otherwise turn the exclusion on."""
    x = get(v, "argocd.excludePipelineRuns")
    if x is None or isinstance(x, bool):
        return []
    return [f"argocd.excludePipelineRuns is {x!r}: true or false, or unset for false"]


def clearance_slack_problems(v):
    """Everything wrong with clearance.slack.* in the resolved values `v`, as messages ([] when off or fine). Used by
    `apron check` and by the renderer, so a cluster that does not pass never renders half a Slack service."""
    out = []
    add = out.append
    s = get(v, "clearance.slack")
    if s is None:
        return out
    if not isinstance(s, dict):
        return ["clearance.slack must be a map (enabled, publicUrl, slackClientId, routes, ...)"]
    en = s.get("enabled")
    if en is not None and not isinstance(en, bool):
        add("clearance.slack.enabled must be true or false")
    if en is not True:
        return out
    k = "clearance.slack"
    if get(v, "components.clearance") is not True:
        add(f"{k}.enabled needs components.clearance: the service runs beside the core and clearance-api")
    if not (get(v, "clearance.people") or get(v, "autopilot.people")):
        add(f"{k}.enabled needs clearance.people: the link page signs people in at people-dex and the core's allowlist names who may link")
    if get(v, "components.gatewayRoutes") is not True:
        add(f"{k}.enabled needs components.gatewayRoutes: people-dex and the link pages are reached through the Gateway")
    chart = str(get(v, "versions.clearance.chart", "") or "")
    try:
        have = tuple(int(x) for x in chart.split("."))
    except ValueError:
        have = ()
    if have < SLACK_MIN_CHART:
        add(f"{k}.enabled needs versions.clearance.chart {'.'.join(map(str, SLACK_MIN_CHART))} or later (first chart with slack.*; "
            f"this cluster pins {chart or 'nothing'}): bump it together with versions.clearance.imageDigest")
    elif have < SLACK_CA_MIN_CHART and get(v, "autopilot.peopleTls") and get(v, "autopilot.peopleTlsClusterCA") is True \
            and (get(v, "clearance.people") or get(v, "autopilot.people")) and get(v, "components.gatewayRoutes") is True:
        add(f"{k}.enabled with autopilot.peopleTls and peopleTlsClusterCA needs versions.clearance.chart "
            f"{'.'.join(map(str, SLACK_CA_MIN_CHART))} or later (SEC-2: clearance-slack reads people-dex's keys over https and needs "
            f"slack.extraVolumes for the CA bundle; this cluster pins {chart}): bump it together with versions.clearance.imageDigest")
    digest = str(get(v, "versions.clearance.slackImageDigest", "") or "")
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
        add(f"{k}.enabled needs versions.clearance.slackImageDigest (ghcr.io/<owner>/clearance-slack, sha256:<64 hex>)")
    if not clearance_slack_url(v)[1]:
        add(f"{k}.publicUrl is required: an https origin with a host name, no path, e.g. https://slack.clearance.example.com "
            "(Slack accepts no other redirect for Sign in with Slack)")
    cid = s.get("slackClientId")
    if not isinstance(cid, str) or not re.fullmatch(r"[0-9]+\.[0-9]+", cid):
        add(f"{k}.slackClientId is required: the Slack app's Client ID (Basic Information), two numbers with a dot, as a quoted string")
    transport = s.get("transport")
    if transport is not None and transport not in ("socket", "events"):
        add(f"{k}.transport must be socket or events (got {transport!r})")
    web = s.get("webUrl")
    if web not in (None, ""):
        if not isinstance(web, str) or not re.match(r"^https?://[^/]+/.*\{id\}", web):
            add(f"{k}.webUrl must be a URL containing {{id}} (the change), e.g. https://clearance.example.com/changes/{{id}}; "
                "leave it unset to send tier 3 to the CLI")
    routes = s.get("routes")
    if routes is not None:
        if not isinstance(routes, dict):
            add(f"{k}.routes must be a map: groups, apps, scopes (name -> channel id) and default, security, ops (a channel id)")
        else:
            for key, val in routes.items():
                if key in _SLACK_ROUTE_MAPS:
                    if not isinstance(val, dict):
                        add(f"{k}.routes.{key} must be a map of name -> channel id")
                        continue
                    for name, ch in val.items():
                        if not (isinstance(ch, str) and _SLACK_CHANNEL.match(ch)):
                            add(f"{k}.routes.{key}[{name}] must be a Slack channel id (C... or G..., not a name; got {ch!r})")
                elif key in _SLACK_ROUTE_ONES:
                    if val not in ("", None) and not (isinstance(val, str) and _SLACK_CHANNEL.match(val)):
                        add(f"{k}.routes.{key} must be a Slack channel id (C... or G..., not a name; got {val!r})")
                else:
                    add(f"{k}.routes.{key} is not a route (groups, apps, scopes, default, security, ops): the service refuses a misspelled key at start")
    mode = get(v, f"{k}.tls.mode", "gateway-existing") or "gateway-existing"
    scheme = get(v, "gateway.scheme") or "http"
    if mode not in ("dns01-route53", "gateway-existing"):
        add(f"{k}.tls.mode must be dns01-route53 or gateway-existing (got {mode!r})")
    elif mode == "gateway-existing":
        if scheme != "https":
            add(f"{k}.tls.mode gateway-existing means TLS already ends in front of the Gateway (gateway.scheme: https, e.g. the "
                "cloud load balancer's certificate); this cluster's Gateway is plain http: use tls.mode: dns01-route53")
    else:
        if not lab_networking(v):
            add(f"{k}.tls.mode dns01-route53 is the lab path (the Gateway serves the certificate, the host resolves to a LAN address); "
                f"runtime {get(v, 'runtime.type')} is not a lab: use tls.mode: gateway-existing (TLS at the load balancer)")
        if scheme == "https":
            add(f"{k}.tls.mode dns01-route53 serves the certificate from the Gateway itself; gateway.scheme: https means TLS ends at a "
                "load balancer in front of it (the https listener would be unreachable): use tls.mode: gateway-existing")
        if get(v, "components.certManager") is not True:
            add(f"{k}.tls.mode dns01-route53 needs components.certManager (cert-manager issues the certificate)")
        d = f"{k}.tls.dns01"
        if not re.fullmatch(r"Z[A-Z0-9]{5,}", str(get(v, f"{d}.hostedZoneID", "") or "")):
            add(f"{d}.hostedZoneID is required: the Route 53 hosted zone of the public URL's domain (Z...)")
        if not re.fullmatch(r"[^@\s]+@[^@\s]+\.[^@\s]+", str(get(v, f"{d}.email", "") or "")):
            add(f"{d}.email is required: the address Let's Encrypt contacts about the certificate")
        region = get(v, f"{d}.region")
        if region not in (None, "") and not re.fullmatch(r"[a-z]{2}(-[a-z]+)+-\d", str(region)):
            add(f"{d}.region must be an AWS region, e.g. us-east-1")
        server = get(v, f"{d}.server")
        if server not in (None, "") and not str(server).startswith("https://"):
            add(f"{d}.server must be the ACME directory URL (https://...); unset is Let's Encrypt production")
        auth = get(v, f"{d}.auth", "serviceAccount") or "serviceAccount"
        if auth not in ("serviceAccount", "static"):
            add(f"{d}.auth must be serviceAccount (no stored key: the cluster's service-account token is exchanged for the role) or static (an IAM user's key pair in Infisical)")
        elif auth == "serviceAccount" and not re.fullmatch(r"arn:aws[a-z-]*:iam::\d{12}:role/\S+", str(get(v, f"{d}.roleARN", "") or "")):
            add(f"{d}.roleARN is required with auth: serviceAccount: the IAM role cert-manager assumes (arn:aws:iam::<account>:role/<name>); "
                "or set auth: static")
    alias = get(v, f"{k}.idp.hostAlias")
    if alias not in (None, ""):
        import ipaddress
        try:
            ipaddress.ip_address(str(alias))
        except ValueError:
            add(f"{k}.idp.hostAlias must be an IP address (where dex.<domain> answers for the pod)")
    cidrs = get(v, f"{k}.idp.cidrs") or []
    if cidrs:
        import ipaddress
        try:
            ok = isinstance(cidrs, list) and all(isinstance(c, str) and ipaddress.ip_network(c, strict=True) for c in cidrs)
        except ValueError:
            ok = False
        if not ok:
            add(f"{k}.idp.cidrs is a list of CIDRs, e.g. [203.0.113.10/32]")
    return out


# --- Clearance's gate rule (W-42; clearance docs/gate.md, "The gate rule") ---------------------------------------------
# clearance.gate.agent.rule is passed through verbatim to the agent chart's gateRule (0.56.0+). The agent compares its
# project ceiling (argocd.projects) exactly ("*": every project) and holds RBAC only in the literal protectedNamespaces, so
# Apron derives both from the rule's literal values when they are unset, and checks them against the rule when they are set.

GATE_RULE_MIN_CHART = (0, 56, 0)
GATE_RULE_KEYS = ("version", "select", "exempt")
GATE_RULE_SELECT_KEYS = ("name", "projects", "namespaces", "labels")
GATE_RULE_EXEMPT_KEYS = ("application", "reason", "expires", "ref")
GATE_RULE_OPTION_KEYS = ("exemptMax", "releaseMax", "exemptionRecheck", "exemptionRecheckTimeout")


def is_glob(s):
    """The agent's matcher reads `*` and `?` (the deny list's globs); `[` is never part of a Kubernetes name, so it counts too."""
    return any(c in str(s) for c in "*?[")


def gate_rule(g):
    """The rule as cluster.yaml sets it, or None when unset or empty (an empty mapping renders nothing, as unset). `g` is a
    getter, g(dotted_key, default)."""
    r = g("clearance.gate.agent.rule", None)
    return r if r not in (None, {}) else None


def _rule_entries(rule):
    sel = rule.get("select") if isinstance(rule, dict) else None
    return [e for e in sel if isinstance(e, dict)] if isinstance(sel, list) else []


def _uniq(xs):
    out = []
    for x in xs:
        if x not in out:
            out.append(x)
    return out


def gate_agent_ceiling(g):
    """(projects, protectedNamespaces) the agent gets: clearance.gate.agent.projects / protectedNamespaces when set (even
    with a rule; `apron check` holds them against it), else, with a rule, the rule's literal projects and namespaces (glob
    values and entries that name none give nothing: check refuses that). Without a rule, what is set (or [])."""
    projs, nss = g("clearance.gate.agent.projects", None), g("clearance.gate.agent.protectedNamespaces", None)
    rule = gate_rule(g)
    if rule is not None:
        ents = _rule_entries(rule)
        if projs is None:
            projs = _uniq(p for e in ents for p in (e.get("projects") or []) if isinstance(p, str) and p and not is_glob(p))
        if nss is None:
            nss = _uniq(n for e in ents for n in (e.get("namespaces") or []) if isinstance(n, str) and n and not is_glob(n))
    return list(projs or []), list(nss or [])


_DNS_LABEL = re.compile(r"[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?")


def tenant_sync_paused(g):
    """tenantOnboarding.syncPaused: {<app>: [<env>, ...]}, the tenant environments whose generated Application renders with
    no automated sync (a migration step: no deploy reaches the environment while it moves). Unset or an empty mapping: nothing
    renders. Returns (problems, ["<app>/<env>", ...]); both app and env are DNS labels, as identity.yaml's appName and env are."""
    raw = g("tenantOnboarding.syncPaused", None)
    if raw is None or raw == {}:
        return [], []
    if not isinstance(raw, dict):
        return ["tenantOnboarding.syncPaused is a mapping of app to its paused environments: {<app>: [<env>, ...]}"], []
    probs, pairs = [], []
    for app, envs in raw.items():
        if not (isinstance(app, str) and _DNS_LABEL.fullmatch(app)):
            probs.append(f"tenantOnboarding.syncPaused: {app!r} is not an app name (a DNS label, as identity.yaml's appName)")
            continue
        if not (isinstance(envs, list) and envs and all(isinstance(e, str) and _DNS_LABEL.fullmatch(e) for e in envs)
                and len(set(envs)) == len(envs)):
            probs.append(f"tenantOnboarding.syncPaused.{app} is a non-empty list of environment names (DNS labels, each once)")
            continue
        pairs.extend(f"{app}/{e}" for e in envs)
    return probs, pairs


def gate_migration_window(g):
    """clearance.gate.migration: {window: true, apps: [...]}, the migration window off the static plugin (apron README,
    "Migrating off the static plugin"). With it open, clearance.gate.agent.gatedSet is allowed beside the static plugin
    (clearance.gate.tenantPlugin true or unset), for the listed apps only: every other app in clearance.gate.apps is held in
    tenant-onboarding even when its identity.yaml says clearanceGate: true. Returns (problems, window apps, held apps); with
    the window closed or unset, ([...], [], [])."""
    block = g("clearance.gate.migration", None)
    if block is None:
        return [], [], []
    if not isinstance(block, dict):
        return ["clearance.gate.migration is a mapping: {window: true, apps: [<app>, ...]}"], [], []
    probs = [f"clearance.gate.migration.{k} is not a setting (window, apps)" for k in sorted(set(block) - {"window", "apps"})]
    window, apps = block.get("window", None), block.get("apps", None)
    if window is not None and not isinstance(window, bool):
        probs.append("clearance.gate.migration.window is true or false")
        window = None
    if apps is not None and not (isinstance(apps, list) and all(isinstance(a, str) and _DNS_LABEL.fullmatch(a) for a in apps)
                                 and len(set(apps)) == len(apps)):
        probs.append("clearance.gate.migration.apps is a list of app names (DNS labels, each once)")
        apps = None
    if not window:
        if apps:
            probs.append("clearance.gate.migration.apps names apps but the window is closed: delete the list with the window "
                         "(clearance.gate.migration), or open it with window: true")
        return probs, [], []
    if not apps:
        probs.append("clearance.gate.migration.window is open with no apps: close it (delete clearance.gate.migration) or name "
                     "the apps moving now in clearance.gate.migration.apps")
        return probs, [], []
    gate_on = g("clearance.gate.enabled", False) is True and (g("zone", "") == "upper" or g("clearance.gate.lowerZone", False) is True)
    if not (gate_on and g("clearance.gate.agent", None) and g("clearance.gate.agent.gatedSet", False) is True):
        probs.append("clearance.gate.migration.window needs the gate, its agent and clearance.gate.agent.gatedSet on this cluster: "
                     "the window moves apps from the static plugin into tenant-onboarding-gated")
    if g("clearance.gate.tenantPlugin", None) is False:
        probs.append("clearance.gate.migration.window is for a cluster on the static plugin: with clearance.gate.tenantPlugin: false "
                     "no tenant Application is on it, and gatedSet needs no window")
    gate_apps = g("clearance.gate.apps", None) or []
    if not (isinstance(gate_apps, list) and gate_apps):
        probs.append("clearance.gate.migration.window needs clearance.gate.apps: with it empty every app in a protected environment "
                     "is on the static plugin, and the window could not hold the others back")
        gate_apps = []
    projs, nss = gate_agent_ceiling(g)
    for a in apps:
        if gate_apps and a not in gate_apps:
            probs.append(f"clearance.gate.migration.apps names {a}, which clearance.gate.apps leaves out: only an app on the static "
                         "plugin moves through the window")
        # tenant-onboarding puts <app>'s Applications in the AppProject <app> and the namespace <type>-<app>-<env>: the agent
        # must see that project and may label only its protectedNamespaces, or the app is never switched once it is off the plugin.
        if "*" not in projs and a not in projs:
            probs.append(f"clearance.gate.migration.apps names {a}, but the agent's projects (clearance.gate.agent.projects, or the "
                         f"rule's literal projects) leave out its project {a}: the agent would never switch it, and it would be ungated "
                         "once its sources are back on Helm")
        if not any(str(n).startswith((f"app-{a}-", f"infra-{a}-")) for n in nss):
            probs.append(f"clearance.gate.migration.apps names {a}, but no namespace of the agent's protectedNamespaces is one of its "
                         f"environments (app-{a}-<env> or infra-{a}-<env>): the agent could not label it, so it would never be gated")
    held = [a for a in gate_apps if a not in apps]
    return probs, list(apps), held


GO_DURATION_MAX_NS = (1 << 63) - 1   # time.Duration is an int64 of nanoseconds


def _go_duration_s(s):
    """A Go time.Duration string (5m, 1h30m, 2160h, 500ms) in seconds, or None when it is not one, or when it is outside
    Go's int64 nanosecond range (time.ParseDuration refuses it, and the agent would not start). Summed exactly in integer
    nanoseconds, as Go does (a fraction is truncated per component)."""
    from fractions import Fraction
    if not isinstance(s, str) or not re.fullmatch(r"([0-9]+(\.[0-9]+)?(ns|us|µs|ms|s|m|h))+", s):
        return None
    unit = {"ns": 1, "us": 1000, "µs": 1000, "ms": 10 ** 6, "s": 10 ** 9, "m": 60 * 10 ** 9, "h": 3600 * 10 ** 9}
    ns = 0
    for n, _, u in re.findall(r"([0-9]+(\.[0-9]+)?)(ns|us|µs|ms|s|m|h)", s):
        ns += int(Fraction(n) * unit[u])
        if ns > GO_DURATION_MAX_NS:
            return None
    return Fraction(ns, 10 ** 9)


def gate_rule_problems(v):
    """clearance.gate.agent.rule and ruleOptions, checked as the agent chart and the agent read them (unknown keys refused:
    the agent decodes the file with KnownFields), plus what only Apron knows: the opt-in, the chart version, the project
    ceiling and the namespaces the agent holds RBAC for. Called only with the gate and its agent on this cluster."""
    out = []
    add = out.append
    g = lambda k, d=None: get(v, k, d)  # noqa: E731
    raw = g("clearance.gate.agent.rule")
    opts = g("clearance.gate.agent.ruleOptions")
    rule = gate_rule(g)
    if raw is not None and not isinstance(raw, dict):
        return [f"clearance.gate.agent.rule is a mapping ({{version: 1, select: [...], exempt: [...]}}), got {raw!r}"]
    if opts is not None and rule is None:
        add("clearance.gate.agent.ruleOptions needs clearance.gate.agent.rule: the options tune the rule's exemptions and releases")
    if opts is not None and not isinstance(opts, dict):
        add(f"clearance.gate.agent.ruleOptions is a mapping ({{{', '.join(GATE_RULE_OPTION_KEYS)}}})")
    elif isinstance(opts, dict):
        for k in sorted(set(opts) - set(GATE_RULE_OPTION_KEYS)):
            add(f"clearance.gate.agent.ruleOptions.{k} is not a setting (only {', '.join(GATE_RULE_OPTION_KEYS)})")
        for k in ("exemptMax", "exemptionRecheck", "exemptionRecheckTimeout"):
            if opts.get(k) is not None and not _go_duration_s(opts.get(k)):
                add(f"clearance.gate.agent.ruleOptions.{k} is {opts.get(k)!r}: a positive Go duration (90s, 5m, 2160h), at most 2562047h (Go's int64 nanoseconds)")
        em = _go_duration_s(opts.get("exemptMax"))
        if em and em > 2160 * 3600:
            add(f"clearance.gate.agent.ruleOptions.exemptMax {opts.get('exemptMax')} is over 2160h: the core bounds an exemption at 90 days, and the agent refuses to start")
        rm = opts.get("releaseMax")
        if rm is not None and (isinstance(rm, bool) or not isinstance(rm, int) or rm < 1):
            add(f"clearance.gate.agent.ruleOptions.releaseMax is {rm!r}: a whole number of at least 1 (rule-caused releases an hour)")
        rc = _go_duration_s(opts.get("exemptionRecheck", "5m")) or 0
        rt = _go_duration_s(opts.get("exemptionRecheckTimeout", "30s")) or 0
        if rc and rt and rt >= rc:
            add("clearance.gate.agent.ruleOptions.exemptionRecheckTimeout must be below exemptionRecheck (chart defaults 30s and 5m): the agent refuses to start otherwise")
    if rule is None:
        return out
    if get(v, "clearance.gate.agent.optIn") is not True:
        add("clearance.gate.agent.rule needs clearance.gate.agent.optIn: true: the rule switches Applications as the opt-in does (the agent chart refuses gateRule without optIn.enabled)")
    try:
        chart_v = tuple(int(x) for x in re.fullmatch(r"(\d+)\.(\d+)\.(\d+)", str(get(v, "versions.clearance.argocdAgentChart") or "")).groups())
    except AttributeError:
        chart_v = (0, 0, 0)
    if chart_v < GATE_RULE_MIN_CHART:
        add("clearance.gate.agent.rule needs versions.clearance.argocdAgentChart 0.56.0 or later (the agent chart's gateRule, W-42): an older chart ignores it")
    for k in sorted(set(rule) - set(GATE_RULE_KEYS)):
        add(f"clearance.gate.agent.rule.{k} is not a setting (only {', '.join(GATE_RULE_KEYS)})")
    ver = rule.get("version")
    if isinstance(ver, bool) or ver != 1:
        add(f"clearance.gate.agent.rule.version is {ver!r}: it must be 1")
    sel, exempt = rule.get("select"), rule.get("exempt")
    if sel is not None and not (isinstance(sel, list) and all(isinstance(e, dict) for e in sel)):
        add("clearance.gate.agent.rule.select is a list of entries ({name, projects, namespaces, labels})")
        sel = []
    if exempt is not None and not (isinstance(exempt, list) and all(isinstance(e, dict) for e in exempt)):
        add("clearance.gate.agent.rule.exempt is a list of entries ({application, reason, expires, ref})")
        exempt = []
    dns = re.compile(r"[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?")
    names = []
    for i, e in enumerate(sel or []):
        nm = e.get("name")
        where = f"clearance.gate.agent.rule.select[{i}]" + (f" ({nm})" if isinstance(nm, str) else "")
        for k in sorted(set(e) - set(GATE_RULE_SELECT_KEYS)):
            add(f"{where}.{k} is not a setting (only {', '.join(GATE_RULE_SELECT_KEYS)})")
        if not (isinstance(nm, str) and dns.fullmatch(nm)):
            add(f"{where} needs a name, a DNS label (it names the entry in the agent's status and records)")
        elif nm in names:
            add(f"{where}: the name {nm} is used twice")
        names.append(nm)
        for k in ("projects", "namespaces"):
            vals = e.get(k)
            if vals is not None and not (isinstance(vals, list) and vals and all(isinstance(x, str) and x.strip() and len(x) <= 253 for x in vals)):
                add(f"{where}.{k} is a non-empty list of globs (strings of 1 to 253 characters)")
        labels = e.get("labels")
        if labels is not None and not (isinstance(labels, dict) and labels and all(
                isinstance(k, str) and k.strip() and len(k) <= 317 and isinstance(x, str) and len(x) <= 63 for k, x in labels.items())):
            add(f"{where}.labels is a non-empty mapping of label key to exact value (quote a value such as \"true\" or \"1\")")
        if not (e.get("projects") or e.get("namespaces") or e.get("labels")):
            add(f"{where} names none of projects, namespaces and labels: it would match everything (write projects: [\"*\"] to mean that)")
    for i, e in enumerate(exempt or []):
        where = f"clearance.gate.agent.rule.exempt[{i}]"
        for k in sorted(set(e) - set(GATE_RULE_EXEMPT_KEYS)):
            add(f"{where}.{k} is not a setting (only {', '.join(GATE_RULE_EXEMPT_KEYS)})")
        app = e.get("application")
        ns_glob, _, name_glob = str(app or "").partition("/")
        if not (isinstance(app, str) and app.count("/") == 1 and ns_glob and name_glob):
            add(f"{where}.application is {app!r}: a glob on <namespace>/<name> of the Application (argocd-apps/<name>)")
        elif not fnmatch.fnmatchcase("argocd-apps", ns_glob):
            add(f"{where}.application {app} can never match: the agent reads Applications in argocd-apps (write argocd-apps/<name>)")
        reason = e.get("reason")
        if not (isinstance(reason, str) and 10 <= len(reason) <= 500):
            add(f"{where}.reason is 10 to 500 characters (it goes into the record)")
        exp = e.get("expires")
        if not (isinstance(exp, str) and (_iso_date(exp) or _rfc3339(exp))):
            add(f"{where}.expires is {exp!r}: a date (2026-12-19, read as 00:00 UTC) or an RFC 3339 time, as a string")
        if e.get("ref") is not None and not isinstance(e.get("ref"), str):
            add(f"{where}.ref is a string (a strip, ticket or pull request)")
    out.extend(_gate_rule_ceiling_problems(v, rule))
    return out


def _iso_date(s):
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", s):
        return False
    try:
        datetime.date.fromisoformat(s)
        return True
    except ValueError:
        return False


def _rfc3339(s):
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}[Tt]\d{2}:\d{2}:\d{2}(\.\d+)?([Zz]|[+-]\d{2}:\d{2})", s):
        return False
    try:
        datetime.datetime.fromisoformat(s.replace("z", "Z").replace("Z", "+00:00").replace("t", "T"))
        return True
    except ValueError:
        return False


def _gate_rule_ceiling_problems(v, rule):
    """The rule never widens what the agent may touch: an Application outside the project ceiling is not seen at all, and
    one outside protectedNamespaces is blocked (reported, never switched). So the render fails when the rule names what
    the ceiling leaves out, or when the ceiling cannot be derived."""
    out = []
    add = out.append
    ents = _rule_entries(rule)
    projs_set, nss_set = get(v, "clearance.gate.agent.projects"), get(v, "clearance.gate.agent.protectedNamespaces")
    projs, nss = gate_agent_ceiling(lambda k, d=None: get(v, k, d))
    for key, val in (("projects", projs_set), ("protectedNamespaces", nss_set)):
        if val is not None and not (isinstance(val, list) and all(isinstance(x, str) and x for x in val)):
            add(f"clearance.gate.agent.{key} is a list of names")
            return out
    for p in projs:
        if p != "*" and is_glob(p):
            add(f"clearance.gate.agent.projects: {p!r} is a glob; the agent compares its projects exactly (\"*\" alone means every project)")
    for n in nss:
        if is_glob(n):
            add(f"clearance.gate.agent.protectedNamespaces: {n!r} is a glob; the agent's RBAC is one Role per listed namespace, so list each one")
    for e in ents:
        nm = e.get("name") or "?"
        ep = [p for p in (e.get("projects") or []) if isinstance(p, str)]
        en = [n for n in (e.get("namespaces") or []) if isinstance(n, str)]
        # projects
        if projs_set is None:
            if not ep:
                add(f"clearance.gate.agent.rule entry {nm} names no project, so the project ceiling cannot be derived from it: "
                    "list clearance.gate.agent.projects (the agent reads only Applications in those projects)")
            for p in ep:
                if is_glob(p):
                    add(f"clearance.gate.agent.rule entry {nm}: project {p!r} is a glob, which the ceiling cannot be derived from: "
                        "list clearance.gate.agent.projects with \"*\" (the agent compares projects exactly)")
        else:
            for p in ep:
                if "*" in projs:
                    continue
                if is_glob(p):
                    add(f"clearance.gate.agent.rule entry {nm}: project {p!r} is a glob, and clearance.gate.agent.projects does not hold \"*\": "
                        "the agent compares projects exactly, so the Applications it matches outside the list are never seen")
                elif p not in projs:
                    add(f"clearance.gate.agent.rule entry {nm}: project {p} is not in clearance.gate.agent.projects: the agent never sees its Applications")
        # namespaces
        if nss_set is None:
            if not en:
                add(f"clearance.gate.agent.rule entry {nm} names no namespace (it matches every namespace of its projects): list "
                    "clearance.gate.agent.protectedNamespaces, or a matched Application outside them is blocked, never switched")
            for n in en:
                if is_glob(n):
                    add(f"clearance.gate.agent.rule entry {nm}: namespace {n!r} is a glob: list its namespaces in "
                        "clearance.gate.agent.protectedNamespaces (the agent holds RBAC only in the namespaces listed there)")
        else:
            for n in en:
                if is_glob(n):
                    if not any(fnmatch.fnmatchcase(x, n) for x in nss):
                        add(f"clearance.gate.agent.rule entry {nm}: namespace {n!r} matches none of clearance.gate.agent.protectedNamespaces: "
                            "every Application it selects would be blocked")
                elif n not in nss:
                    add(f"clearance.gate.agent.rule entry {nm}: namespace {n} is not in clearance.gate.agent.protectedNamespaces: "
                        "its Applications would be blocked (reported, never switched)")
    if not projs:
        add("clearance.gate.agent needs projects: list clearance.gate.agent.projects, or name literal projects in the rule")
    if not nss:
        add("clearance.gate.agent needs protectedNamespaces: list clearance.gate.agent.protectedNamespaces, or name literal namespaces in the rule")
    return out


PRODUCT_DOMAIN_RE = re.compile(r"[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)+")


def product_domain_problems(g):
    """clearance.productDomain (clearance N-7, docs/product-domain.md): what is wrong with it. Where Clearance is on, apron check
    also refuses it unset (Clearance 0.75.0 renders nothing without it)."""
    out = []
    d = g("clearance.productDomain", None)
    if d is not None and (not isinstance(d, str) or (d and (not PRODUCT_DOMAIN_RE.fullmatch(d) or len(d) > 200
                                                             or any(len(x) > 63 for x in d.split("."))))):
        out.append(f"clearance.productDomain is {d!r}: a lower-case DNS name of two or more labels, each at most 63 characters, "
                   "at most 200 in all (clearance docs/product-domain.md)")
    return out
