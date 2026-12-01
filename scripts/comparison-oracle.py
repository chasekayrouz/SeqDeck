#!/usr/bin/env python3
"""Independent unit and affine alignment oracles, Biopython 1.85; development only."""
import json, sys, random
from pathlib import Path
from runpy import run_path
from Bio import Align, __version__
assert __version__ == '1.85'
root=Path(__file__).resolve().parent.parent
inputs=run_path(str(root/'scripts/synthetic-inputs.py'))
r=inputs['comparison_reference']()
rc=inputs['reverse_complement']
cases=inputs['comparison_cases'](r)
for case in cases:
 q,partial,circular=case['query'],case['partial'],case['circular']
 a=Align.PairwiseAligner(mode='global',match_score=0,mismatch_score=-1,open_gap_score=-1,extend_gap_score=-1)
 if partial: a.query_left_gap_score=0; a.query_right_gap_score=0
 targets=[r+r] if circular and partial else ([r[i:]+r[:i] for i in range(len(r))] if circular else [r])
 scores=[a.score(t,query) for t in targets for query in [q,rc(q)]]
 a.mismatch_score=-4; a.open_gap_score=-6; a.extend_gap_score=-1
 if partial: a.query_left_gap_score=0; a.query_right_gap_score=0
 affine=[a.score(t,query) for t in targets for query in [q,rc(q)]]
 case.update(editDistance=int(-max(scores)),alignmentCost=int(-max(affine)))
data={'provenance':'Biopython 1.85 PairwiseAligner; match 0; mismatch/open/extend -1; partial query-end gaps 0; both orientations; exhaustive circular rotations for whole mode. Literal ambiguity scoring. Synthetic inputs.', 'cases':cases}
data['provenance'] += ' Affine: match 0, mismatch -4, first gap base -6, subsequent -1. Native refinement cases are global in given orientation.'
a=Align.PairwiseAligner(mode='global',match_score=0,mismatch_score=-4,open_gap_score=-6,extend_gap_score=-1)
rng=random.Random(61928)
pairs=[('A','C'),('AAAA','AA'),('ACGT','GTAC'),('ACGTNNN','ACGTRNN'),('A'*100,'A'),('A','A'*100)]
for i in range(80):
 ref=''.join(rng.choice('ACGT') for _ in range(rng.randrange(12,100)))
 qry=list(ref)
 for _ in range(rng.randrange(1,12)):
  op=rng.randrange(3); p=rng.randrange(len(qry))
  if op==0: qry[p]=rng.choice('ACGTN')
  elif op==1: qry[p:p]=rng.choices('ACGT',k=rng.randrange(1,12))
  elif len(qry)>12: del qry[p:p+rng.randrange(1,10)]
 pairs.append((ref,''.join(qry)))
data['affineRefinements']=[dict(reference=ref,query=qry,cost=int(-a.score(ref,qry))) for ref,qry in pairs]
p=root/'Fixtures/Comparison/oracle.json'
if '--check' in sys.argv: assert json.loads(p.read_text()) == data
else: p.write_text(json.dumps(data,indent=2)+'\n')
print(f'PASS: {len(cases)} independent alignments; score/interpretation comparisons allow alternative equivalent gap placements')
