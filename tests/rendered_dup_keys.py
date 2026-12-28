#!/usr/bin/env python3
"""tests/rendered_dup_keys.py RENDER_DIR... - no rendered manifest sets the same key twice in one mapping.

Argo CD and kubectl keep the last one without a word, so the first block's settings are lost as soon as the two differ, and
a strict reader refuses the file. An Application's Helm values written as text (helm.values) are read the same way; other
text blocks are not. Prints one line per problem and exits 1 if there is any, or if a render dir holds no document."""
import os, re, sys
import yaml

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "hack"))
from apronlib import ApronError, strict_safe_load


def documents(text):
    """Each document of a file, after as many blank lines as stand before it: messages then name the file's own lines.
    The marker itself becomes three spaces, so content on its line (`--- {a: 1}`) is read."""
    marks = [m.start() for m in re.finditer(r"^---(?=\s|\Z)", text, re.M)]
    yield text[:marks[0]] if marks else text
    for a, b in zip(marks, marks[1:] + [len(text)]):
        yield "\n" * text.count("\n", 0, a) + "   " + text[a + 3:b]


def helm_values(doc):
    """The Helm values an Argo CD Application carries as text."""
    if not isinstance(doc, dict) or doc.get("kind") != "Application":
        return
    spec = doc.get("spec") or {}
    for src in [spec.get("source")] + (spec.get("sources") or []):
        values = ((src or {}).get("helm") or {}).get("values")
        if isinstance(values, str):
            yield values


def main(roots):
    problems, total, embedded = [], 0, 0
    for root in roots:
        count, base = 0, os.path.basename(root.rstrip("/"))
        for d, _, fs in os.walk(root):
            # A chart's templates and *.tmpl.yaml are Go templates, not plain YAML; its Chart.yaml and values.yaml are read.
            if "/chart/templates/" in d + "/":
                continue
            for f in sorted(fs):
                if not f.endswith((".yaml", ".yml")) or f.endswith(".tmpl.yaml"):
                    continue
                p = os.path.join(d, f)
                name = f"{base}:{os.path.relpath(p, root)}"
                try:
                    with open(p, encoding="utf-8") as fh:
                        text = fh.read()
                except (OSError, UnicodeDecodeError) as e:
                    problems.append(f"{name}: not readable: {e}")
                    continue
                for part in documents(text):
                    try:
                        doc = strict_safe_load(part, name)
                        count += doc is not None  # a file with only comments proves nothing
                        for values in helm_values(doc):
                            strict_safe_load(values, f"{name} (helm.values, its own line numbers)")
                            embedded += 1
                    except ApronError as e:
                        problems.append(str(e))
                    except yaml.YAMLError as e:
                        problems.append(f"{name}: not readable as YAML: {str(e).splitlines()[0]}")
        if count == 0:
            problems.append(f"{root}: no YAML document found (missing or empty render dir)")
        total += count
    print("\n".join(problems))
    print(f"{total} documents in {len(roots)} renders, {embedded} Helm values texts", file=sys.stderr)
    return 1 if problems or not roots else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
