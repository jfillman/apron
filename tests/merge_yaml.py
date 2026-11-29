#!/usr/bin/env python3
"""tests/merge_yaml.py BASE-FILE YAML... - BASE-FILE's cluster.yaml with the YAML arguments deep-merged over it, printed.

tests/lib.sh refuse() used to append the YAML to the file. That made a second top-level key whenever the base already had the
block (`clearance:`), which a reader that silently keeps the last one let pass and one that refuses a duplicate key (AW-4) turns
into a refusal for the wrong reason. Merging gives the case the one block it means to test.
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "hack"))
from apronlib import dumps_yaml, load_yaml, loads_yaml  # noqa: E402


def merge(base, over):
    """deep_merge, except that an empty mapping in `over` replaces the base's block (`generated: {}` means "no generated block")."""
    if not isinstance(base, dict) or not isinstance(over, dict) or over == {}:
        return over
    out = dict(base)
    for k, v in over.items():
        out[k] = merge(base.get(k), v)
    return out


if sys.argv[2].startswith(" "):
    # Indented lines continue the file's last block (a nested key): appended as they always were, no second top-level key is made.
    print(open(sys.argv[1]).read().rstrip("\n"))
    print("\n".join(sys.argv[2:]))
    sys.exit(0)
base = load_yaml(sys.argv[1])
print(dumps_yaml(merge(base, loads_yaml("\n".join(sys.argv[2:]), "appended YAML"))))
