# tests/cases/61-duplicate-keys.sh (see tests/run.sh)
# group: render
# secs: 4
# needs: eks
echo "== 61. a duplicate key in cluster.yaml is refused, naming the file, the key and both lines (AW-4; a second autopilot: block silently dropped hardenedRuntime: gvisor)"
DK="${TMP}/dupkey"
mkdir -p "${DK}/top" "${DK}/nested" "${DK}/flow" "${DK}/ok"
python3 hack/check.py --cluster "${K}/dev/cluster.yaml" >/dev/null 2>&1 && ok "dup keys: the base cluster passes check" || bad "dup keys: the base cluster fails check"

dup_refused() { # dup_refused LABEL DIR KEY  (DIR/cluster.yaml holds the duplicate)
  local label="$1" d="$2" key="$3" lines first second
  lines="$(grep -n "^ *${key}:" "${d}/cluster.yaml" | cut -d: -f1 | head -2 | tr '\n' ' ')"; first="${lines%% *}"; second="${lines#* }"; second="${second% }"
  if python3 hack/check.py --cluster "${d}/cluster.yaml" >/dev/null 2>"${d}/err"; then bad "dup keys: check accepted ${label}"; return; fi
  grep -qF "duplicate key '${key}'" "${d}/err" && ok "dup keys: check refuses ${label}: $(head -1 "${d}/err" | sed 's|.*/cluster.yaml|cluster.yaml|' | cut -c1-120)" || bad "dup keys: ${label} refused for another reason: $(head -1 "${d}/err")"
  grep -q "cluster.yaml:${second}: " "${d}/err" && grep -q "first set at line ${first}," "${d}/err" && ok "dup keys: ${label}: names the file and both lines (${first}, ${second})" || bad "dup keys: ${label}: lines ${first} and ${second} are not both named: $(head -1 "${d}/err")"
  if python3 hack/render.py --cluster "${d}/cluster.yaml" --out "${d}/out" >/dev/null 2>&1; then bad "dup keys: render accepted ${label}"; else ok "dup keys: render refuses ${label} too"; fi
}

# 1. top level: two autopilot: blocks, the case that lost hardenedRuntime: gvisor
cp "${K}/dev/cluster.yaml" "${DK}/top/cluster.yaml"
printf 'autopilot:\n  hardenedRuntime: gvisor\nautopilot:\n  people: [alice]\n' >>"${DK}/top/cluster.yaml"
dup_refused "a second top-level autopilot: block" "${DK}/top" autopilot
# 2. nested: the same key twice inside one block
nodom "${K}/dev/cluster.yaml" >"${DK}/nested/cluster.yaml"
printf 'clearance:\n  productDomain: clearance.hangar.io\n  api:\n    coverageCacheSeconds: 30\n    coverageCacheSeconds: 60\n' >>"${DK}/nested/cluster.yaml"
dup_refused "a key twice inside a nested block" "${DK}/nested" coverageCacheSeconds
# 3. a flow mapping on one line
nodom "${K}/dev/cluster.yaml" >"${DK}/flow/cluster.yaml"
printf 'clearance: {productDomain: clearance.hangar.io, api: {coverageCacheSeconds: 30, coverageCacheSeconds: 60}}\n' >>"${DK}/flow/cluster.yaml"
if python3 hack/check.py --cluster "${DK}/flow/cluster.yaml" >/dev/null 2>"${DK}/flow/err"; then bad "dup keys: check accepted a key twice in a flow mapping"
elif grep -q "duplicate key 'coverageCacheSeconds'" "${DK}/flow/err"; then ok "dup keys: check refuses a key twice in a flow mapping"
else bad "dup keys: a flow-mapping duplicate was refused for another reason: $(head -1 "${DK}/flow/err")"; fi
# 4. apron render (the CLI) stops on it as well, before it writes anything
cp "${DK}/top/cluster.yaml" "${DK}/ok/cluster.yaml"
if bash ./apron render --out "${DK}/ok" >"${DK}/ok/out" 2>&1; then bad "dup keys: apron render accepted a duplicate key"
elif grep -q "duplicate key 'autopilot'" "${DK}/ok/out"; then ok "dup keys: apron render stops on it"
else bad "dup keys: apron render failed for another reason: $(tail -2 "${DK}/ok/out" | head -1)"; fi
# 5. the same key at different levels, and in different list items, is not a duplicate
python3 -c '
import sys; sys.path.insert(0, "hack")
from apronlib import loads_yaml
d = loads_yaml("a: {b: 1}\nb: 2\nl:\n  - n: 1\n  - n: 2\n  - {n: 3}\n", "x")
assert d == {"a": {"b": 1}, "b": 2, "l": [{"n": 1}, {"n": 2}, {"n": 3}]}, d' && ok "dup keys: the same name at different levels or in different list items is accepted" || bad "dup keys: a legal repeat of a name was refused"
# 6. the fleet file (PyYAML path of apron_fleet.py) and Glidepath's values file are read the same way
printf 'scm: {owner: acme}\nclusters: []\nclusters: []\n' >"${DK}/fleet.yaml"
if python3 -c 'import yaml' 2>/dev/null; then
  python3 -c '
import sys; sys.path.insert(0, "hack")
from apronlib import ApronError, strict_safe_load
try:
    strict_safe_load(open(sys.argv[1]).read(), "clusters.yaml")
except ApronError as e:
    assert "clusters.yaml:3: duplicate key '"'"'clusters'"'"' (first set at line 2" in str(e), e
else:
    raise SystemExit("accepted")' "${DK}/fleet.yaml" && ok "dup keys: the PyYAML readers refuse a duplicate key too (fleet file, Glidepath's values)" || bad "dup keys: strict_safe_load accepted a duplicate key"
fi
# 7. a flow duplicate inside a list item names the file and the line too
python3 -c '
import sys; sys.path.insert(0, "hack")
from apronlib import ApronError, loads_yaml
try:
    loads_yaml("items:\n  - {n: 1, n: 2}\n", "cluster.yaml")
except ApronError as e:
    assert str(e).startswith("cluster.yaml:2: duplicate key '"'"'n'"'"'"), e
else:
    raise SystemExit("accepted")' && ok "dup keys: a flow duplicate in a list item names the file and the line" || bad "dup keys: a flow duplicate in a list item lost its location"
# 8. a YAML merge key is not a duplicate (PyYAML readers): <<: *defaults still works, and an explicit key may override a merged one;
#    a real duplicate next to a merge key is still refused
if python3 -c 'import yaml' 2>/dev/null; then
  python3 -c '
import sys; sys.path.insert(0, "hack")
from apronlib import ApronError, strict_safe_load
d = strict_safe_load("defaults: &d {enabled: true, n: 1}\nfeature:\n  <<: *d\n  n: 2\n", "v.yaml")
assert d["feature"] == {"enabled": True, "n": 2}, d
try:
    strict_safe_load("defaults: &d {a: 1}\nf:\n  <<: *d\n  x: 1\n  x: 2\n", "v.yaml")
except ApronError as e:
    assert "duplicate key '"'"'x'"'"'" in str(e), e
else:
    raise SystemExit("accepted a duplicate beside a merge key")' && ok "dup keys: a merge key (<<: *defaults) still works; a real duplicate beside it is refused" || bad "dup keys: merge-key handling is wrong"
fi
# 9. merge sources are validated: a duplicate inside a merged mapping, a merge source that is no mapping, nested merges
if python3 -c 'import yaml' 2>/dev/null; then
  python3 -c '
import sys; sys.path.insert(0, "hack")
from apronlib import ApronError, strict_safe_load
def refused(text, want):
    try:
        strict_safe_load(text, "v.yaml")
    except ApronError as e:
        assert want in str(e), (text, e)
    else:
        raise SystemExit("accepted: " + text)
refused("f: {<<: {n: 1, n: 2}}\n", "duplicate key '"'"'n'"'"'")
refused("d: &d {<<: {n: 1, n: 2}}\ng: {<<: *d}\n", "duplicate key '"'"'n'"'"'")
refused("a: &a {x: 1}\nb: &b {y: 2}\nf: {<<: *a, <<: *b}\n", "duplicate key '"'"'<<'"'"'")
refused("f: {<<: 5}\n", "takes a mapping or a list of mappings")
refused("f: {<<: [{a: 1}, 3]}\n", "takes a mapping or a list of mappings")
d = strict_safe_load("a: &a {x: 1}\nb: &b {y: 2}\nf: {<<: [*a, *b], z: 3}\n", "v.yaml")
assert d["f"] == {"x": 1, "y": 2, "z": 3}, d' && ok "dup keys: merge sources are validated (duplicates inside them, non-mapping sources); a list of mappings still merges" || bad "dup keys: merge-source validation is wrong"
fi
