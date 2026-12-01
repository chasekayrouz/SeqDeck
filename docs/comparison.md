# Sequence comparison

From an open reference, **Compare Sequences…** (⇧⌘A) opens a temporary workspace.
Choose whole-sequence or partial-read intent, then add FASTA/GenBank files, records
from the library, or pasted FASTA/GenBank/raw DNA. Files, records and text may also be
dropped on the comparison. The strict import parsers are reused; invalid non-whitespace
characters in raw DNA are reported, never silently removed. Queries never become
repository records. Each has a session identity, input provenance and DNA SHA-256;
file inputs also retain their source filename and record ordinal, and file and pasted
inputs the SHA-256 of their source bytes. Results bind the reference record's ID, DNA
checksum and topology at the time of the run, and the query snapshot. Reference
annotations are projected into the selected alignment.

The comparison itself is read-only: running, navigating, copying and exporting it write
no DNA, annotations, topology, source files or verification status. A comparison changes
a record only through [Accept Changes](#accepting-changes), a reviewed edit that commits
one new version. Closing the tab or quitting discards the session; sessions are never saved.

The overview shows each independent query on the original reference axis; muted
regions are uncovered. Click a query/overview or a difference to navigate. Previous/
next buttons visit consecutive discrepancy events. Drag either base row to select
alignment columns; ⌘C copies that row as displayed, without gaps. The Copy Selection
menu explicitly offers reference, aligned query, or query in its original strand.
Reverse queries retain descending original query coordinates. Unplaced queries can
be copied in full. Changing intent automatically reruns the same inputs.

## Multiple alignment and protein effects

With at least two placed queries, **Multiple** merges their independent reference
alignments onto one shared column axis; **Pairwise** retains the selected read view.
Up to 32 queries are supported. Each reference bond gets enough insertion columns for
the longest insertion there, with shorter insertions padded on the right. This is a
reference-centered alignment: insertion strings are left-aligned, not aligned to one
another, and no phylogenetic inference is made. The consensus row shows each column's
single most frequent query symbol (a gap counts; ties show `.`) as a tally, not an
inferred consensus sequence. Partial-read uncovered
cells remain distinct from deletion gaps. Circular and reverse placements retain
original coordinates and the pairwise engine's uncertainty/search limits.

The protein rows derive from reference CDS locations, frame and supported genetic
code. Difference details classify synonymous, missense, nonsense, start/stop loss,
in-frame indels and frameshifts where determinable. Unsupported or ambiguous cases
are labeled unknown/not assessed. Protein effects use HGVS-like notation.
Substitutions use the
aligned read codon when fully known, so changes in the same codon combine; otherwise
the event is evaluated against the reference codon. Indels are evaluated individually
against the reference CDS, so these labels are not a prediction of the read's complete
protein after all its changes.

Annotation edits, and Undo, Redo or History restores that leave the reference's DNA and
topology unchanged, retain the alignment and refresh protein rows. After any change to
the reference's DNA or topology, the results stay as a stale snapshot of the earlier
version and the workspace offers Re-run against the current version. Closing the tab or
restoring the library from a backup discards the session. Export Image/Copy Image use
the displayed Pairwise or Multiple view and include enabled protein rows; PDF can
paginate whole alignments. None of these actions accepts a read's bases into the
reference or saves a verification decision.

## Accepting changes

The Changes list turns the placed queries' discrepancy events into proposed reference
edits. Equivalent indels in a repeat become one change at its leftmost placement. Each
proposal lists the reads that support it, the covering reads that show the reference
allele, and the reads that show something else, show an ambiguous base or do not cover
it. Overlapping alternatives need an explicit choice. A change cannot be accepted when
it would write an ambiguous read base, when only reads with more than one equally good
placement show it, when it crosses or could slide across a circular origin, or when no
supporting read spans it and its flanking bases.

Applying the accepted changes opens a review of every feature outcome and commits one
`accept_changes` version under the rules of
[ADR 0002](adr/0002-feature-coordinates-under-dna-edits.md). An indel may be applied at
another equivalent placement in its window so that it does not land on a feature
boundary; the resulting DNA is the same. The version records the
supporting reads, their checksums and the evidence counts. It is an ordinary reviewed,
undoable edit: it does not mark the record or the reads as verified. The comparison
then reruns against the new version.

## Engine and limits

SeqDeck uses two small MIT-licensed native components, statically linked for offline
operation: [Edlib](https://github.com/Martinsos/edlib) 1.3.9.post1 (commit
`42aa8fa7051fb2aa1c4f144c5eda22a0e753f026`) for fast placement discovery and
[KSW2](https://github.com/lh3/ksw2) (commit
`289609bd9e5381a13b16239d0a7703f1ff03f9ca`) for affine candidate scoring and traceback.
Only KSW2's portable scalar global routine/header are compiled, unmodified. Parasail
and WFA2 were considered; this subset avoids SIMD/build machinery and a larger runtime
surface. Biopython is an independent development oracle, never shipped code.

**Affine costs:** literal match 0, mismatch 4, first gap base 6, each additional gap
base 1. A length-k gap costs `6 + (k-1)` (KSW2 arguments open=5, extend=1, whose
convention is `open + k*extend`). A substitution costs less than a new gap, while a
long indel can extend without repeatedly paying to open. Gaps are not merged after
alignment; sequence evidence and the dynamic-programming objective determine them.
The synthetic circular regression expects one 46 bp deletion and two substitutions,
with affine cost 59 and edit distance 48.

Both query orientations are evaluated. Linear/unknown whole mode is global, with
penalized ends. Unknown topology is reported, never inferred circular. Partial mode
retains HW/infix discovery: the entire query aligns; reference flanks are free and
uncovered. Query ends are not clipped or quality-trimmed. Accepted paths consume every
query base; rejected queries remain entirely unaligned. The similarity gate
is at most 30% minimum unit edits of query length (whole: larger input length), rounded
down with a minimum of one. It is a discovery limit, not statistical confidence.
Affine display paths can have more unit edits than the discovery optimum.

Circular discovery uses a doubled reference. Partial candidates span at most one lap;
whole candidates cover complete laps. HW endpoints, nearby rotations and short exact
end anchors supply bounded whole candidates. At most 128 bp, every rotation is tested.
Unit scores filter the candidate gate but do not rank final placements: all retained
candidates are compared by affine cost, with safe score lower bounds pruning losers.
The bounded rotation search stops early only at a zero unit score: rotations whose unit
distance equals the length difference can still differ in gap-opening cost.

Partial endpoints are discovered by unit distance, not exhaustive affine infix
search. A better affine placement may be outside those spans; nonzero partial results
are marked search-limited. Large whole-circle searches also report this limit unless
the affine cost reaches the proven bound (0 for equal lengths, otherwise length
difference + 5). Complex rearrangements, terminal repeats and divergent ends can defeat
candidate discovery. Multi-lap partial placements are rejected. These limits are
separate from the exact affine refinement of each examined span.

Refinement starts with a narrow diagonal band and widens until cost <= band width
(or the full matrix is covered). Because costs are nonnegative and each gap base
costs at least 1, any path leaving that band cannot improve the score. The seed path
supplies a finite affine upper bound of six times its unit distance. Swift independently
rescores the returned CIGAR and checks complete base accounting. Calls exceeding
100 million band cells fail explicitly, without falling back to fragmented unit paths.
Limits are 100 kb per sequence, 32 queries and 20 MB per input file.

Equal affine-cost placements are reported as provisional. Placement ties prefer forward
orientation, then lower reference start, then shorter span. KSW2's fixed recurrence
provides deterministic path ties (paired state before deletion before insertion);
there is no blanket minimization of indel count or enumeration of equivalent paths.
Repeats can leave equally valid gap coordinates; a displayed deletion is not a uniquely
established biological breakpoint. Nearby and separated genuine indels have regression
coverage.

Alignment runs in a detached task. Cancellation checks surround every native call
and discards unpublished work; an individual native call is not interruptible.
Generation tokens and reference identity/checksum checks reject late work. Each
completed analysis has a distinct canvas identity.

## Coordinates and statistics

All internal positions are original **zero-based** input indices. Each alignment
column contains optional reference/query positions and oriented bases (a gap has no
position), plus a reference insertion boundary. On linear DNA boundaries are 0…N;
on circular DNA they are 0…N−1, with 0 the N|1 bond. Reference traversal may wrap once;
each reference and query base is consumed at most once. Reverse query position is
`queryLength − 1 − orientedIndex`. Rotations/complements are analysis transforms.
UI nucleotide coordinates are **one-based inclusive**, with arrows showing traversal.
Insertions display flanking base numbers (`1100|1101`, `N|1`, or before 1/after N),
not a fictitious reference nucleotide. Event ranges are half-open alignment columns.

- **Compared coverage:** consumed distinct reference bases / full reference length.
  Includes reference bases opposite query gaps; it does not mean exact support.
- **Exact identity:** equal unambiguous A/C/G/T pairs / all alignment columns,
  including insertions, deletions and ambiguity in the denominator.
- **Discrepancy events:** maximal consecutive runs of the same difference kind in
  query traversal. Each event also reports its affected-base count. Substitutions,
  insertions, deletions and ambiguous paired bases remain distinguishable.
- **Unaligned query:** original query bases not consumed in alignment / query length.
- **Whole exact agreement:** whole intent, full reference coverage, zero differences,
  and no detected tied/capped placement. This never establishes experimental verification.

IUPAC symbols are retained and both engines score them literally (no wildcard equalities).
Any paired column with an ambiguous symbol is classified as ambiguous even if both
letters are equal. Exact agreement never counts such columns.

## Design references and tests

The design drew on SnapGene's published [Sanger workflow](https://support.snapgene.com/hc/en-us/articles/10384298841364-Align-Sanger-Reads-to-a-Reference-Sequence),
[whole-plasmid workflow and examples](https://support.snapgene.com/hc/en-us/articles/27510766722836-Align-a-Whole-Plasmid-Sequence-to-a-Reference-Plasmid-Sequence),
and [overview interpretation](https://support.snapgene.com/hc/en-us/articles/13875251171476-How-do-I-Interpret-the-Align-to-Reference-Map-View).
SeqDeck adopts independent query placement, annotation context and discrepancy navigation.
It does not process sequencing traces and stores no verification flags.

`ComparisonTests` and `AffineComparisonTests` cover original-coordinate accounting,
ordinary substitutions/indels, independent and nearby deletions, long gaps, terminal
query differences, circular rotations and both orientations. Affine scores computed
independently with Biopython 1.85 are committed and checked against the native
refinement; a separate full-matrix Swift Gotoh oracle exhausts short circular rotations.
The comparison fixtures are deterministic synthetic inputs generated by scripts in
`scripts/`; [`Fixtures/Comparison/README.md`](../Fixtures/Comparison/README.md) records
how each one is produced and checked. The [deterministic synthetic GenBank pair](../Fixtures/RegressionGenBank/README.md)
is a permanent regression for circular import and affine deletion/substitution accounting.
`./scripts/swift.sh test` runs these tests; `./scripts/comparison-acceptance.sh` drives
the comparison workspace in a debug build against a temporary library. Passing them
shows that the engine reproduces these cases. It does not make a comparison
experimental verification of a construct.
