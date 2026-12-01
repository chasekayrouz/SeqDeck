#!/usr/bin/env python3
"""Regenerate/check a small independent Bio.Restriction 1.85 cut oracle."""
import argparse
import json
from pathlib import Path
from Bio import __version__
from Bio.Restriction import EcoRI, SmaI, PstI, BsaI, ApoI, BamHI
from Bio.Seq import Seq

CASES = [
    ("EcoRI-linear-double", "GAATTCGAATTC", False, [EcoRI]),
    ("SmaI-blunt", "CCCGGG", False, [SmaI]),
    ("PstI-three-prime", "CTGCAG", False, [PstI]),
    ("BsaI-forward", "GGTCTCAAAAAA", False, [BsaI]),
    ("BsaI-reverse", "AAAAAAGAGACC", False, [BsaI]),
    ("ApoI-ambiguous-pattern", "AAATTCGAATTT", False, [ApoI]),
    ("EcoRI-circular-origin", "AATTCG", True, [EcoRI]),
    ("BsaI-circular-offsite", "GGTCTCA", True, [BsaI]),
    ("EcoRI-BamHI-linear", "GAATTCGGATCC", False, [EcoRI, BamHI]),
    ("EcoRI-BamHI-circular", "GAATTCGGATCC", True, [EcoRI, BamHI]),
]

def outcome(name, sequence, circular, enzymes):
    cuts = sorted({(bond - 1) % len(sequence) if circular else bond - 1
                   for enzyme in enzymes for bond in enzyme.search(Seq(sequence), linear=not circular)})
    if circular:
        sizes = [len(sequence)] if not cuts else sorted((cuts[(i + 1) % len(cuts)] - cuts[i]) % len(sequence) or len(sequence) for i in range(len(cuts)))
    else:
        sizes = sorted(b-a for a,b in zip([0]+[c for c in cuts if 0 < c < len(sequence)], [c for c in cuts if 0 < c < len(sequence)]+[len(sequence)]))
    return dict(name=name, sequence=sequence, circular=circular, enzymes=[str(e) for e in enzymes], topCuts=cuts, fragmentSizes=sizes)

payload = dict(biopython=__version__, source="Bio.Restriction; REBASE emboss v404 (2024)", cases=[outcome(*case) for case in CASES])
text = json.dumps(payload, indent=2) + "\n"
path = Path(__file__).resolve().parent.parent / "Fixtures/Restriction/oracle.json"
parser = argparse.ArgumentParser()
parser.add_argument("--check", action="store_true")
args = parser.parse_args()
if args.check:
    assert path.read_text() == text, "Oracle mismatch; inspect data and regenerate deliberately"
    print(f"PASS: {len(CASES)} Biopython {__version__} reference cases")
else:
    path.write_text(text)
    print(path)
