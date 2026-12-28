#!/usr/bin/env python3
"""tests/rendered_dup_keys.py RENDER_DIR... - no rendered manifest sets the same key twice in one mapping.

Argo CD and kubectl keep the last one without a word, so the first block's settings are lost as soon as the two differ, and
a strict reader refuses the file. Prints one line per problem and exits 1 if there is any, or if no document was read."""
import os, re, sys
import yaml

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "hack"))
from apronlib import ApronError, strict_safe_load


def main(roots):
    problems, count = [], 0
    for root in roots:
        for d, _, fs in os.walk(root):
            # Helm chart templates and *.tmpl.yaml are Go templates, not plain YAML.
            if "/chart/" in d + "/":
                continue
            for f in sorted(fs):
                if not f.endswith((".yaml", ".yml")) or f.endswith(".tmpl.yaml"):
                    continue
                p = os.path.join(d, f)
                name = f"{os.path.basename(root.rstrip('/'))}:{os.path.relpath(p, root)}"
                text = open(p).read()
                starts = [0] + [m.end() for m in re.finditer(r"^---[^\n]*\n", text, re.M)] + [len(text)]
                for a, b in zip(starts, starts[1:]):
                    try:
                        # The blank lines keep the file's own line numbers in the message.
                        strict_safe_load("\n" * text.count("\n", 0, a) + re.sub(r"^---[^\n]*\n?\Z", "", text[a:b], flags=re.M), name)
                        count += 1
                    except ApronError as e:
                        problems.append(str(e))
                    except yaml.YAMLError as e:
                        problems.append(f"{name}: not readable as YAML: {str(e).splitlines()[0]}")
    if count == 0:
        problems.append("no YAML document found in any render dir (vacuous)")
    print("\n".join(problems))
    print(f"{count} documents checked", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
