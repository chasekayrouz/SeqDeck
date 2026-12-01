#!/usr/bin/env python3
"""Generate synthetic circular-import and affine-alignment regressions, offline."""
import argparse
import hashlib
from pathlib import Path


def fixtures():
    # Explicit 64-bit LCG makes generation independent of Python random versions.
    state = 20260929
    bases = []
    for _ in range(10883):
        state = (state * 6364136223846793005 + 1) & ((1 << 64) - 1)
        bases.append('ACGT'[(state >> 32) % 4])
    for pos in (2500, 4248):
        bases[pos] = 'C'
    # Distinct flanks fix the intended deletion boundary without copying source DNA.
    bases[4403], bases[4449] = 'A', 'C'
    bases[4404], bases[4450] = 'G', 'T'
    reference = ''.join(bases)
    query = bases.copy()
    for pos in (2500, 4248):
        query[pos] = 'T'
    del query[4404:4450]
    # Rotate at reference base 10867, adjusted for the preceding deletion.
    start = 10866 - 46
    query = ''.join(query[start:] + query[:start])
    query = query.translate(str.maketrans('ACGT', 'TGCA'))[::-1]

    def genbank(name, dna, features=''):
        lines = [f'LOCUS       {name} {len(dna)} bp DNA circular SYN 01-JAN-2026',
                 'DEFINITION  Wholly synthetic regression sequence; not a biological construct.',
                 'FEATURES             Location/Qualifiers']
        if features:
            lines.append(features)
        lines.append('ORIGIN')
        for start in range(0, len(dna), 60):
            chunk = dna[start:start + 60].lower()
            lines.append(f'{start + 1:9d} ' + ' '.join(chunk[i:i + 10] for i in range(0, len(chunk), 10)))
        return ('\n'.join(lines) + '\n//\n').encode()

    annotations = []
    for i in range(39):
        start = 20 + i * 240
        annotations.append(f'     misc_feature    {start}..{start + 60}\n                     /label="Synthetic region {i + 1}"')
    annotations.append('     promoter        10867..2\n                     /label="Synthetic origin marker"\n                     /ApEinfo_fwdcolor="#c6c9d1"\n                     /ApEinfo_revcolor="#c6c9d1"')
    return {'synthetic-circle.gb': genbank('synthetic_circle', reference, '\n'.join(annotations)),
            'synthetic-deletion.gbk': genbank('synthetic_query', query)}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true', help='verify committed bytes without rewriting')
    args = parser.parse_args()
    directory = Path(__file__).resolve().parent.parent / 'Fixtures/RegressionGenBank'
    for name, data in fixtures().items():
        path = directory / name
        if args.check:
            if path.read_bytes() != data:
                raise SystemExit(f'Fixture differs: {name}')
        else:
            path.write_bytes(data)
        print(f'{name}: {hashlib.sha256(data).hexdigest()}')
