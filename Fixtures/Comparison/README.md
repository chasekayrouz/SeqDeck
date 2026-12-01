# Synthetic comparison data

Wholly synthetic test data: arbitrary DNA from seeded generators, not claimed functional
constructs. No generator calls SeqDeck, so no expected value comes from the code under test.

`scripts/comparison-fixtures.py` generates `expected.gb`, `whole.fasta` and `reads.fasta`:
the 6 kb expected circular record with invented annotations, and its queries, using
Python Random seed 5002026. Whole query: rotation, one substitution, an N, 3 inserted
and 4 deleted bases. Reads include reverse/origin-crossing and partial coverage.

`scripts/synthetic-inputs.py` generates the short references from fixed seeds, using only
the Python standard library: the 98-base reference of the comparison tests and of
`oracle.json` (seed 209), the 132-base reference of the accept-change tests (seed 3898),
and both cases of `circular-terminal-indels.json` (seed 8000). It writes the references
into the Swift tests, and `python3 scripts/synthetic-inputs.py --check` verifies the
committed literals and files.

`oracle.json` records Biopython 1.85 PairwiseAligner scores for eleven compact cases built
from the 98-base reference, including affine costs (match 0, mismatch 4, first gap base 6,
extension 1), and 86 independent native-refinement cases. `scripts/comparison-oracle.py --check`
reproduces them with Biopython 1.85; Python is optional development tooling, not packaged.
Circular whole cases exhaust every reference rotation in the oracle, independently of
SeqDeck's placement seeding. Swift tests also verify original-coordinate mapping, input
accounting and known differences.

`circular-terminal-indels.json` is a circular-alignment regression. Its 80 bp and 6,000 bp
circular references each have a query that starts at rotation 2 and carries seven inserted
bases, four at its start and three before its final two bases, and no other edit, so the
queries are 87 and 6,007 bases long. The length difference makes seven edits a lower bound
at every rotation and in either orientation, and the constructed alignment at rotation 2
attains it. An independent Biopython 1.85 check reproduces the condition the fixture guards
against: the best local placement points at rotations 0 and 4, where a full lap costs eight
edits, while rotation 2 costs seven. Swift tests include both query orientations, full coordinate
and base accounting, plus a separate exhaustive rotation/orientation oracle for short
deterministic cases.
