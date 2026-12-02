# Third-party software and data in SeqDeck

SeqDeck is released under the MIT License, Copyright (c) 2026 Chase Kayrouz. This
document lists everything in SeqDeck that comes from someone else: code, data, file
formats, product names and test data. For each item it gives the license, where the
license text is kept and whether the item is part of the app.

Paths in this document are paths in the SeqDeck source repository,
<https://github.com/chasekayrouz/SeqDeck>. A copy of this document is also inside the app,
in `SeqDeck.app/Contents/Resources`.

## Summary

| Item | License | License text in the source repository | In the app |
| --- | --- | --- | --- |
| SeqDeck | MIT | `LICENSE` | Yes |
| edlib 1.3.9.post1 | MIT | `Sources/CEdlib/LICENSE` | Yes, compiled in |
| KSW2 | MIT | `Sources/CKsw2/LICENSE.txt` | Yes, compiled in |
| Restriction-enzyme table from Biopython 1.85 and REBASE | Biopython License Agreement | `docs/biopython-license.rst` | Yes |
| Calculations adapted from Biopython 1.85 | Biopython License Agreement | `docs/biopython-license.rst` | Yes, compiled in |
| DNA ladder specifications | Factual product data; see below | None | Yes |
| GenBank records and fragments from NCBI | No NCBI restriction; see below | None | No, tests only |
| Two cara/plasmid sample files | MIT | `Fixtures/PublicGenBank/cara-LICENSE` | No, tests and README showcase |
| Two UniProtKB protein sequences | CC BY 4.0 | None; see below | No, tests only |

The app carries the full license texts of SeqDeck, edlib, KSW2 and the Biopython License
Agreement, together with this document, in `SeqDeck.app/Contents/Resources`.

## Software compiled into SeqDeck

### edlib

- What: `edlib.cpp` and `edlib.h` from edlib 1.3.9.post1, commit
  `42aa8fa7051fb2aa1c4f144c5eda22a0e753f026` of <https://github.com/Martinsos/edlib>.
  SeqDeck uses it to find where a sequence aligns during comparison.
- Where: `Sources/CEdlib/`, with notes in `Sources/CEdlib/README.md`.
- License: MIT, Copyright (c) 2014 Martin Šošić. Full text in `Sources/CEdlib/LICENSE`.

### KSW2

- What: `ksw2_gg.c` and `ksw2.h` from <https://github.com/lh3/ksw2>, commit
  `289609bd9e5381a13b16239d0a7703f1ff03f9ca`. Only the portable global aligner is
  compiled. SeqDeck uses it to refine alignments during comparison.
- Where: `Sources/CKsw2/`, with notes in `Sources/CKsw2/README.md`.
- License: MIT, Copyright (c) 2018- Dana-Farber Cancer Institute and 2017-2018 Broad
  Institute, Inc. Full text in `Sources/CKsw2/LICENSE.txt`.

## Data and code derived from Biopython

Biopython is at <https://biopython.org>. The full text of the Biopython License Agreement,
as distributed with Biopython 1.85, is in `docs/biopython-license.rst`. That file also
contains the BSD 3-Clause License, which some Biopython modules offer as an alternative.

### Restriction-enzyme table

- What: the 729 restriction enzymes SeqDeck knows, each with its name, recognition
  sequence and cut positions, in `Sources/SeqDeckCore/Enzymes.tsv`. The table keeps only
  enzymes with one fully specified double-strand cut.
- Source: derived from `Bio/Restriction/Restriction_Dictionary.py` in Biopython 1.85,
  Copyright (C) 2004 Frederic Sohm, part of the Biopython distribution and governed by its
  license. That file was generated from REBASE, the restriction enzyme database
  (<http://rebase.neb.com>), using its EMBOSS-format files, version 404 (2024).
  `scripts/extract-restriction-catalog.py` repeats the derivation and checks it.
- License: Biopython License Agreement. Full text in `docs/biopython-license.rst`.
- In the app: the table is copied to `SeqDeck.app/Contents/Resources`, and the app reads
  it from there.
- Citation for REBASE: Roberts RJ, Vincze T, Posfai J, Macelis D. REBASE: a database for
  DNA restriction and modification: enzymes, genes and genomes. *Nucleic Acids Research*
  51(D1):D629–D630 (2023). doi:10.1093/nar/gkac975.

### Protein properties and melting temperature

`Sources/SeqDeckCore/SequenceAnalysis.swift` is SeqDeck's own Swift code, written to give
the same results as these Biopython 1.85 modules and using their constants:

- `Bio.SeqUtils.ProtParam`: protein analysis. Copyright 2003 Yair Benita.
- `Bio.SeqUtils.IsoelectricPoint`: isoelectric point by bisection with the Bjellqvist pK
  values. Copyright 2003 Yair Benita; revisions copyright 2020 by Tianyi Shi.
- `Bio.Data.IUPACData`: average amino-acid masses. Copyright 2000 Andrew Dalke.
- `Bio.SeqUtils.MeltingTemp`: nearest-neighbor melting temperature (`Tm_NN`).
  Copyright 2004-2008 by Sebastian Bassi; copyright 2013-2018 by Markus Piotrowski.

Each of these modules is offered under the Biopython License Agreement or the BSD 3-Clause
License. SeqDeck uses them under the Biopython License Agreement, whose text is in
`docs/biopython-license.rst`.

The scientific methods are those of Bjellqvist and colleagues (isoelectric point),
Pace and colleagues, 1995 (extinction coefficients), and SantaLucia, 1998
(nearest-neighbor parameters).

## DNA ladders

SeqDeck's virtual gel offers nine commercial DNA ladders, defined in
`Sources/SeqDeckCore/VirtualGel.swift`. For each ladder SeqDeck stores the band sizes,
which sizes run together as one band, the mass of DNA per band at the stated load where the
vendor gives one, and which bands the vendor marks as reference bands. These values are
factual product specifications taken from each vendor's public product documentation. No
vendor image, logo or document is copied. The app shows each ladder's source address when
you point at a ladder lane or band in the gel.

| Catalog number | Vendor | Product | Source |
| --- | --- | --- | --- |
| N3232 | NEB | 1 kb DNA Ladder | <https://www.neb.com/en-us/products/n3232-1-kb-dna-ladder> |
| N3200 | NEB | 1 kb Plus DNA Ladder | <https://www.neb.com/en-us/products/n3200-1-kb-plus-dna-ladder> |
| N0550 | NEB | Quick-Load Purple 1 kb Plus DNA Ladder | <https://www.neb.com/en-us/products/n0550-quick-load-purple-1-kb-plus-dna-ladder> |
| N3231 | NEB | 100 bp DNA Ladder | <https://www.neb.com/en-us/products/n3231-100-bp-dna-ladder> |
| SM0311 | Thermo Scientific | GeneRuler 1 kb DNA Ladder | <https://assets.thermofisher.com/TFS-Assets/LSG/manuals/MAN0013004_GeneRuler_1kb_DNALadder_250ug_UG.pdf> |
| SM1331 | Thermo Scientific | GeneRuler 1 kb Plus DNA Ladder | <https://assets.thermofisher.com/TFS-Assets/LSG/manuals/MAN0013047_GeneRuler_1kb_Plus_DNALadder_250ug_UG.pdf> |
| SM0321 | Thermo Scientific | GeneRuler 100 bp Plus DNA Ladder | <https://assets.thermofisher.com/TFS-Assets/LSG/manuals/MAN0013008_GeneRuler_100bp_Plus_DNALadder_50ug_UG.pdf> |
| 10787018 | Invitrogen | 1 Kb Plus DNA Ladder | <https://assets.thermofisher.com/TFS-Assets/LSG/manuals/1Kb_Plus_DNA_ladder_man.pdf> |
| AM7720 | Invitrogen | Lambda DNA/HindIII Markers | <https://www.thermofisher.com/order/catalog/product/AM7720> |

NEB, Thermo Scientific, Invitrogen, GeneRuler, Quick-Load and the other product and company
names are trademarks of their owners. They are used only to identify the products. SeqDeck
is not affiliated with or endorsed by New England Biolabs, Thermo Fisher Scientific or any
other ladder vendor. Check the datasheet for your own lot before relying on a ladder's
values.

## SnapGene file format

SeqDeck can import SnapGene `.dna` files. It reads them with its own Swift code in
`Sources/SeqDeckCore/SnapGene.swift` and contains no SnapGene software or library. The app
declares the `com.gslbiotech.dna` file type so that Finder can offer SeqDeck for these
files. The SnapGene and GSL Biotech names and trademarks belong to their owner. SeqDeck is
not affiliated with or endorsed by GSL Biotech or SnapGene.

SeqDeck's documentation also cites public help pages of SnapGene and Benchling as design
references. Benchling is a trademark of its owner, and SeqDeck is not affiliated with or
endorsed by Benchling.

## Reference definitions

SeqDeck implements the IUPAC nucleotide and amino-acid codes, the NCBI genetic codes 1
(standard) and 11 (bacterial, archaeal and plant plastid), and the INSDC feature-location
syntax from their published specifications. No third-party code or files are used for them.

## Test data in the source repository

SeqDeck uses these records in its tests. The README showcase also displays the
`pT2-BN-SVPuro-CAG-EGFP` sample from cara/plasmid. The records ship in the source
repository. `Fixtures/README.md` describes the fixtures.

### GenBank records from NCBI

- Twelve complete GenBank records in `Fixtures/PublicGenBank/`: CP174338.1, CP199606.1,
  FJ517647.1, J01749.1, L09137.2, M77789.2, MN996867.1, OQ630424.1, X06403.1, X52328.1,
  X67019.1 and X81837.1. They were retrieved from NCBI and are kept byte for byte; see
  `Fixtures/PublicGenBank/README.md`.
- Short fragments of GenBank records inside test code: a 113-base stretch of U62637.1
  (positions 1342–1454), repeated to make a test record, in
  `Tests/SeqDeckAppTests/ImageExportTests.swift`; a 40-base stretch of M77789.2 (pUC19,
  positions 216–255), written in mixed case and with one base replaced by `N`, in
  `Tests/SeqDeckCoreTests/SnapGeneImportTests.swift`; and the T7 promoter and lac operator
  sequences (19 and 21 bases, as in X52328.1) placed in a synthetic test record by an
  acceptance check under `Sources/SeqDeckApp/` that is compiled only into debug builds.
- Terms: NCBI places no restrictions of its own on the use or distribution of GenBank data,
  but some submitters may claim patent, copyright or other intellectual property rights in
  data they have submitted. See <https://www.ncbi.nlm.nih.gov/genbank/about/>.

### cara/plasmid sample files

- `Fixtures/PublicGenBank/pCMV-CAT-T7-SB100X.gb` and
  `Fixtures/PublicGenBank/pT2-BN-SVPuro-CAG-EGFP.gb` come from the cara/plasmid repository,
  <https://github.com/cara/plasmid>, at commit `23a7f355742705912983d364523bac7f9b280f35`.
- License: MIT, Copyright (c) 2026 cara. Full text in `Fixtures/PublicGenBank/cara-LICENSE`.

### UniProtKB protein sequences

- `Tests/SeqDeckCoreTests/AnalysisAndLibraryTests.swift` uses the full 238-residue
  sequence of UniProtKB P42212 (green fluorescent protein) and residues 1–24 of UniProtKB
  P02768 (human serum albumin) to check protein calculations.
- Source: The UniProt Consortium, <https://www.uniprot.org>. UniProt applies the Creative
  Commons Attribution 4.0 International License (CC BY 4.0) to the copyrightable parts of
  its databases (<https://creativecommons.org/licenses/by/4.0/>); see
  <https://www.uniprot.org/help/license>. The P02768 residues are an excerpt of that entry.

### Reference outputs generated with Biopython

`Fixtures/PublicGenBank/biopython-reference.json`, `Fixtures/Restriction/oracle.json` and
`Fixtures/Comparison/oracle.json` are outputs produced by running Biopython 1.85, which the
tests compare against SeqDeck's results. Some expected values written into the tests were
computed the same way. These files contain no Biopython code. The GenBank reference output
repeats content of the records above, so the notes for those records apply to it too.

## Provided by macOS

SeqDeck uses these parts of macOS and does not include copies of them: SQLite (the system
`libsqlite3`), the Swift runtime and standard library, and Apple's frameworks, including
AppKit, SwiftUI, Foundation and CryptoKit. Interface symbols and fonts also come from
macOS. The app icon is drawn at build time by `scripts/make-icon.swift`.

## README showcase artwork

The footer uses the [GitHub mark from Octicons](https://github.com/primer/octicons/blob/v9.6.0/icons/mark-github.svg)
(© 2020 GitHub, Inc., [MIT license](https://github.com/primer/octicons/blob/v9.6.0/LICENSE)).
The Invertocat is a trademark of GitHub, Inc.
