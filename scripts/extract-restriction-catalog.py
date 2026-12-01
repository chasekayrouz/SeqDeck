#!/usr/bin/env python3
"""Regenerate SeqDeck's single-cut catalog from pinned Biopython 1.85 source."""
import argparse
import ast
import hashlib
from pathlib import Path

PINNED_SHA256 = "2a79099295dbad6061ea67a11e053787c591fcb2eb10fc8c0f89ead908dfa02b"
parser = argparse.ArgumentParser()
parser.add_argument("source", type=Path, help="Biopython 1.85 Bio/Restriction/Restriction_Dictionary.py")
parser.add_argument("--check", action="store_true")
args = parser.parse_args()
raw = args.source.read_bytes()
assert hashlib.sha256(raw).hexdigest() == PINNED_SHA256, "Unexpected upstream file/version"
source = ast.parse(raw.decode())
entries = {}
for node in source.body:
    if (isinstance(node, ast.Assign) and len(node.targets) == 1 and
        isinstance(node.targets[0], ast.Subscript) and isinstance(node.targets[0].value, ast.Name) and
        node.targets[0].value.id == "rest_dict"):
        entries[ast.literal_eval(node.targets[0].slice)] = ast.literal_eval(node.value)
rows = []
for name, info in sorted(entries.items()):
    top, bottom_from_end, second_top, second_bottom, site = info["charac"]
    if (top is not None and bottom_from_end is not None and
        second_top is None and second_bottom is None and
        all(base in "ACGTRYSWKMBDHVN" for base in site)):
        rows.append(f"{name}\t{site}\t{top}\t{len(site) + bottom_from_end}")
assert len(entries) == 1088 and len(rows) == 729
output = "# Biopython 1.85 Restriction_Dictionary.py; REBASE emboss v404 (2024); single double-strand cut only\n" + "\n".join(rows) + "\n"
destination = Path(__file__).resolve().parent.parent / "Sources/SeqDeckCore/Enzymes.tsv"
if args.check:
    assert destination.read_text() == output, "Bundled catalog differs from pinned source"
    print(f"PASS: {len(rows)} pinned enzyme definitions")
else:
    destination.write_text(output)
    print(destination)
