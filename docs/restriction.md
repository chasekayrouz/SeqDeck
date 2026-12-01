# Maps and virtual restriction analysis

SeqDeck's Sequence Map, Linear Map and Plasmid Map, and the combined Map + Sequence view, present the current version of one DNA record. The sequence view retains nucleotide/translation inspection; the linear view opens circular DNA at base 1; the plasmid view is available only for records declared circular. The same feature expression supplies every layout. Resolved local spans can be drawn; unresolved/remote expressions stay in the inspector. A joined origin-spanning feature remains one feature with separate visible segments. Map, site and digest results are temporary per-tab state: they are never saved, and a change to the record's DNA or topology recomputes them. None of these views or analyses writes to the library.

## Interaction choices

Benchling's [sequence overview](https://help.benchling.com/hc/en-us/articles/39110680274189-DNA-and-RNA-sequence-overview), [annotation lesson](https://help.benchling.com/hc/en-us/articles/9684225694093-Sequence-Annotation), and [restriction guide](https://help.benchling.com/hc/en-us/articles/38609319462669-View-restriction-enzymes) informed the three-view selector, one sequence-specific Digests panel, cut-count search, site-to-map navigation and fragment-to-source highlighting. SeqDeck uses a compact native control and local analysis. It does not copy Benchling assets or offer vendor purchasing, reaction conditions or saved digests. Selected map view is remembered per open tab in memory. Selected enzymes and digest results are temporary. When a tab's analysis first completes, its selection starts as the unique 6+ cutters: enzymes with exactly one recognition event, at least six specified (non-N) recognition bases, and one representative per identical isoschizomer pattern. Clear All empties the selection. Sets replaces it with Unique 6+ cutters, Unique cutters, Common lab enzymes or Type IIS (outside cutters), and Select Shown adds every displayed enzyme that cuts. The panel filters by enzyme name, recognition sequence, cut count, site length, end type, Type IIS cleavage and isoschizomer representatives, and sorts by name, count or first cut. The common-lab list chooses display defaults and representatives only. It makes no claim about availability. Every site of a selected enzyme is listed and can be stepped through.

Unique cutters are bold. Map labels read “EcoRI (396)”, where the number is the one-based base before the top-strand cut; a circular origin cut is shown as the final base and a linear start as 0. Hovering a label gives the full cut wording. In the Sequence Map each selected site shows a recognition box on both strands and the staggered cut: the top-strand bond, the single-stranded region between strands and the bottom-strand bond. The site inspector and fragment list give overhang sequences read 5′→3′ on the top strand; blunt, native and mixed coincident ends make no sequence claim.

Every cut site keeps its own tick. On the Plasmid Map, closely spaced sites share one label that names up to three enzymes and counts the rest; choosing a site in the Digests panel shows its details. Linear Map cut labels stack in rows above the axis. Plasmid Map labels are placed on each side of the circle in angular order and swept apart to avoid collisions. A feature name is drawn inside its Linear Map bar, or along its Plasmid Map arc, only when it fits; otherwise the Linear Map shows it on hover and the Plasmid Map moves it to a side label. Every feature remains listed in the inspector.

## Enzyme catalog and rights

`Sources/SeqDeckCore/Enzymes.tsv` was derived from Biopython **1.85** `Bio/Restriction/Restriction_Dictionary.py` (Copyright 2004 Frederic Sohm), whose header records that it was generated from **REBASE EMBOSS files version 404 (2024)**. The [upstream file](https://github.com/biopython/biopython/blob/biopython-185/Bio/Restriction/Restriction_Dictionary.py) is distributed under the [Biopython License Agreement](https://github.com/biopython/biopython/blob/biopython-185/LICENSE.rst); the full text is in [`biopython-license.rst`](biopython-license.rst) and in the app bundle. [`third-party.md`](third-party.md) lists this and SeqDeck's other third-party notices. Source SHA-256: `2a79099295dbad6061ea67a11e053787c591fcb2eb10fc8c0f89ead908dfa02b`; derived TSV SHA-256: `16692bb0aaba49083c957e2b1347d38419ac86f8d4fb1c4eefbf4b15bd744850`. The generator retained the original name, recognition motif and the two specified offsets; bottom offset was converted from the source's offset relative to the recognition end into an offset from its beginning. No Python is needed at runtime.
`python3 scripts/extract-restriction-catalog.py <pinned source> --check` verifies the complete derivation and upstream hash offline.

The bundled **729** definitions have one fully specified double-strand cut per recognition event and valid IUPAC recognition text. Of the source's 1,088 entries, the 334 uncharacterized-cut entries and 25 two-double-strand-cut entries are excluded. Isoschizomers retain their separate names. Methylation sensitivity, star activity, Type IIB two-cut behavior, nicking enzymes, variable recognition spacing, reaction conditions and commercial metadata are not modeled. Type IIS cuts beyond the recognition motif are supported when both strand cuts fall on the molecule (or wrap a circle).

## Coordinate and digest semantics

Internal recognition starts are zero-based base indices. Top and bottom cleavage positions are **bonds**, zero-based from the sequence start. A linear molecule has bonds `0...length`; circular bond `0` is the origin and positions wrap modulo length. UI locations describe a cut as “after base N”, “origin (between length and 1)” on a circle, or “before base 1” at a linear start. Reverse recognition uses the reverse complement of the IUPAC pattern and transforms both offsets. Palindromic recognition is counted once. A stored ambiguous base is counted only when *every* possible base matches the pattern; speculative cuts are not reported. For DNA with unknown topology, restriction analysis uses linear boundary rules and Plasmid Map is unavailable.

A cutter count means the number of recognized, fully defined double-strand cleavage events on this sequence, not the number of distinct cut bonds. The panel filters 0, 1, 2, 3+ or an exact integer typed into search. Selection filters use the top-strand cut bond; “only inside” and “only outside” require at least one cut. Circular selections may cross the origin; the filter consumes their selected spans.

The virtual digest groups coincident top-strand bonds for fragment boundaries, while retaining every enzyme/site that contributed to a bond. A linear molecule with N interior cut bonds yields N+1 fragments, including native terminal ends. A circular molecule with N distinct bonds yields N fragments; zero cuts return one intact molecule. Every fragment stores its size, bond coordinates, origin-wrap flag and boundary sites/overhangs. Coincident sites with different overhang patterns are marked mixed; SeqDeck does not assert one physical end sequence. Fragment selection highlights the source map, including both visible portions of an origin-crossing fragment.

The virtual gel holds up to three sample lanes from the same record and one or two
vendor DNA ladders. A lane captures its own enzyme set, can be renamed, and can
represent uncut DNA. The built-in ladders are factual product specifications: for each
ladder SeqDeck stores the vendor's catalog number, the published band sizes and their
grouping (such as a listed doublet), the per-band mass at the stated load where the
vendor publishes one, and the bands the vendor marks as reference bands. Each ladder
also stores the product page or datasheet those values were checked against, and the
gel shows that source with the ladder. No vendor image, logo or document is included.
[`third-party.md`](third-party.md) lists the sources and carries the trademark statement.

Band position is linear in log(bp) between shared display bounds, including bands
smaller than 100 bp when present. Near-identical sizes co-migrate. Clicking a sample
band lists every fragment in it; choosing a listed fragment, or double-clicking a band
that holds one fragment, selects its source coordinates on the map.
Brightness uses a relative-mass illustration, not a quantitative fluorescence model.
Uncut circular DNA appears as a dashed linear-length equivalent with a caveat, since
supercoiled and nicked forms have different mobility. Gel percentage, digestion
efficiency and actual circular-form mobility are not simulated. Lanes are temporary,
per-tab state. Export Image and Copy Image retain all displayed lanes and ladders;
SVG omits the gradient and glow effects.
