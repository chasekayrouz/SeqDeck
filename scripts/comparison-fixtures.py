#!/usr/bin/env python3
"""Generate wholly synthetic acceptance data; no laboratory input is read."""
from pathlib import Path
import random
root = Path(__file__).resolve().parent.parent / 'Fixtures/Comparison'
rng = random.Random(5002026)
dna = ''.join(rng.choice('ACGT') for _ in range(6000))
features = [('promoter','151..220','inducible promoter'),('CDS','221..1720','reporter'),('CDS','complement(2301..3200)','resistance'),('rep_origin','3801..4350','replication origin'),('CDS','join(5501..6000,1..100)','origin-spanning gene')]
s = 'LOCUS       SeqDeck_expected 6000 bp DNA circular SYN 01-JAN-2026\nDEFINITION  Wholly synthetic comparison acceptance plasmid.\nFEATURES             Location/Qualifiers\n'
for typ,loc,label in features:
    s += f'     {typ:<16}{loc}\n                     /label="{label}"\n'
s += 'ORIGIN\n'
for i in range(0,len(dna),60): s += f'{i+1:>9} {dna[i:i+60].lower()}\n'
s += '//\n'
(root/'expected.gb').write_text(s)
q = list(dna)
q[450] = 'A' if q[450] != 'A' else 'C'
q[800] = 'N'
q = ''.join(q[:1100]) + 'GGA' + ''.join(q[1100:1400]) + ''.join(q[1404:])
q = q[5000:] + q[:5000]
(root/'whole.fasta').write_text('>Consensus rotated with substitution insertion deletion and N\n'+q+'\n')
rc = lambda s: s.translate(str.maketrans('ACGT','TGCA'))[::-1]
read = dna[5700:] + dna[:450]
read = read[:300] + ('A' if read[300] != 'A' else 'C') + read[301:]
(root/'reads.fasta').write_text('>Reverse read across reference origin\n'+rc(read)+'\n>Reporter read\n'+dna[250:1100]+'\n>Resistance read\n'+rc(dna[2350:3100])+'\n')
print(root)
