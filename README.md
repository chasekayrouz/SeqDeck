# SeqDeck

[![SeqDeck in light mode with a circular plasmid map, a translated sequence, a virtual gel, a read alignment and a linear feature map.](docs/images/SeqDeck-showcase.png)](https://github.com/chasekayrouz/SeqDeck)

*The screenshots show SeqDeck 0.7.1 with the [pT2-BN-SVPuro-CAG-EGFP sample from cara/plasmid](Fixtures/PublicGenBank/README.md). The comparison uses synthetic sequencing reads.*

SeqDeck is a native macOS app for keeping, viewing and editing DNA sequences on your own
Mac. Your sequences live in a local library. There is no account and no server, and the app
contains no networking code.

> **Early release.** SeqDeck 0.7.1 is an early public release and is still being developed.
> Read the [limitations](docs/user-guide.md#limitations) before you trust it with sequences
> you can't replace, and keep independent copies of anything important.

## Features

- **Library.** Folders, Favorites, library-wide search and a recoverable Trash.
  Rename, move and Trash can be undone. Several windows can be open at once, and each
  window's tabs come back at the next launch.
- **Import.** FASTA, GenBank and SnapGene `.dna` files, with a review of what will be
  stored and a warning for sequences already in the library. Each import keeps the original
  file byte for byte. Files can also be opened without importing them.
- **Viewing.** Sequence, linear map and plasmid map views, and a map-and-sequence split.
  Zoom, feature tracks, GC content and repeat tracks. Find DNA (exact, IUPAC codes, or up to
  three mismatches), peptides, feature names and positions.
- **Editing.** Annotation editing, including qualifiers, multi-part locations, colors and
  draggable feature ends. Edit DNA, Set Origin, Reverse Complement, Set Topology and Paste
  with Features each show what will happen to the features before anything is saved. Every
  saved edit to a record's content becomes a new version of the record and can be undone.
  Record History compares versions and can restore an earlier one as a new version.
- **Analysis.** ORFs and frame translations, protein properties for coding sequences, and
  melting temperature for short selections. Restriction sites, virtual digests and a
  virtual gel with named DNA ladders. See [restriction analysis](docs/restriction.md).
- **Comparison.** Temporary pairwise and multiple alignment of other sequences, such as
  sequencing reads, against a record, with predicted protein effects. Differences can be
  accepted one by one and saved, after a review, as a new version. See
  [sequence comparison](docs/comparison.md).
- **Export.** FASTA, GenBank, a selection, or a whole folder with a checksummed manifest.
  PDF, PNG and SVG images. `.seqdeck` bundles to move records between SeqDeck libraries.
- **Backup.** Back up, verify a backup, back up automatically on quit, restore the whole
  library, or restore chosen records from a backup.

## Requirements

- A Mac with Apple silicon. There is no Intel build.
- macOS 14 or later. SeqDeck has been built and tested only on macOS 27; earlier versions
  are declared as supported but have not been tested.

## Install

Released downloads are published on the
[Releases](https://github.com/chasekayrouz/SeqDeck/releases) page. If no release is listed
there yet, build SeqDeck from source as described below.

1. Download the disk image of the release, named like `SeqDeck-0.7.1-macOS-arm64.dmg`.
2. Optionally, check the download. Run `shasum -a 256` on the file in Terminal and compare
   the result with the checksum published with the release.
3. Open the disk image and drag SeqDeck to Applications. Then open SeqDeck from
   Applications.

Release downloads are signed with a Developer ID and notarized by Apple. An app you build
from source is signed only for your own Mac. The user guide covers
[installing](docs/user-guide.md#install) and [uninstalling](docs/user-guide.md#uninstall).

## Your library

- Your library is in `~/Library/Application Support/SeqDeck/`. The folder holds an SQLite
  database and a `Backups` folder.
- An import stores the original file unchanged alongside the parsed record.
- Deleting a sequence moves it to SeqDeck's Trash, where it keeps its folder and can be
  restored. SeqDeck has no command to empty the Trash or permanently delete a record.
- The Repository menu has Back Up Repository…, Verify Backup…, Restore Repository from
  Backup… and Restore Records from Backup…. A setting, on by default, also makes a backup
  when you quit if the newest one is more than 24 hours old.

See [your library](docs/user-guide.md#your-library) and
[backups and recovery](docs/user-guide.md#backups-and-recovery) in the user guide.

## Updating

1. Quit every copy of SeqDeck.
2. Replace SeqDeck in Applications with the new version, then open it.

The first launch of a newer version may upgrade your library. Before it does, SeqDeck saves
a pre-migration backup in the library's `Backups` folder. Upgrades are one-way: an older
version refuses to open a library that a newer version has upgraded. See
[updating](docs/user-guide.md#updating).

## Limitations

The [user guide](docs/user-guide.md#limitations) has the full list. In short:

- **Run one copy at a time.** SeqDeck does not lock the library against a second running
  copy. Quit older versions before opening a newer one: an older copy still running could
  write to a library that the newer version has upgraded and leave it unopenable.
- **Keep independent copies.** SeqDeck's backups are not encrypted. Unless you choose another
  place with Back Up Repository…, they go to the `Backups` folder inside the library folder,
  on the same disk. Automated tests cover failure and rollback paths on temporary
  libraries; they do not establish behavior under power loss, a full disk or failing
  hardware. Don't make SeqDeck the only copy of sequences you can't replace.
- **Bounded file support.** The GenBank reader is not a full implementation of the
  INSDC specification. A feature location SeqDeck can't interpret is kept exactly as
  written; you can see it and edit its label and qualifiers, but not its position. SnapGene
  import reads DNA, topology and features; other SnapGene data stays only in the stored
  original file. Exports carry what SeqDeck models, not every line of the original header.
- **Comparison is not verification.** SeqDeck reads no chromatograms or trace quality and
  does no assembly. Accepting a change edits the record; it does not mark a construct as
  verified.
- **Restriction analysis** covers 729 enzymes, each with one fully specified double-strand
  cut. It does not model methylation, star activity or enzymes that cut on both sides
  of their site (Type IIB).
- **Not yet established:** behavior over long sessions, with very large libraries or with
  multiple displays. Memory use with chromosome-scale sequences has not been measured.

## Privacy

SeqDeck contains no networking code: no accounts, telemetry or update checks. It reads a
sequence file only when you import it, open it or drop it on the app.

## Build from source

You need a full Xcode installation (not only the Command Line Tools), selected for
command-line use with `xcode-select`. SeqDeck is built with Xcode 27; earlier versions of
Xcode are untested.

```sh
git clone https://github.com/chasekayrouz/SeqDeck.git
cd SeqDeck
./scripts/swift.sh test        # run the test suite
./scripts/build-app.sh         # build dist/SeqDeck-Development.app
```

`./scripts/swift.sh` runs Xcode's `swift` (`xcrun swift`) with the arguments you give it.
`./scripts/smoke-test.sh` builds a debug executable and runs it against a new temporary
library, including recovery from a damaged and a missing library file. It starts the app,
so a SeqDeck window appears while it runs.

### Which library a build opens

SeqDeck chooses its library from the app's bundle identifier:

- **`./scripts/build-app.sh` with no argument** builds `dist/SeqDeck-Development.app`,
  named "SeqDeck Development". It keeps its own separate library in
  `~/Library/Application Support/SeqDeck Development/`, so you can try it next to the
  downloaded app. A bundle with any name other than `SeqDeck.app` gets the same development
  identity and library.
- **A bundle named `SeqDeck.app`**, for example `./scripts/build-app.sh dist/SeqDeck.app`,
  has the same identity as the download (`com.chasekayrouz.seqdeck`). It opens your real
  library in `~/Library/Application Support/SeqDeck/` and may upgrade it: a build with a
  newer library format upgrades the library at launch, and older versions can then no
  longer open it. Back up first.
- **`swift run`, a bare executable, or a bundle with any other identifier** refuses to
  start unless `SEQDECK_DATABASE_PATH` names a library for it.

To run any build against a library of its own, name the library file with
`SEQDECK_DATABASE_PATH`. SeqDeck creates the folder if needed. Library settings then go to a
separate preferences domain, but view options such as which tracks are shown still use the
app's own preferences; `CFFIXED_USER_HOME` moves those too:

```sh
open -n -a dist/SeqDeck-Development.app \
  --env SEQDECK_DATABASE_PATH="$HOME/SeqDeckTest/Library/repository.sqlite" \
  --env CFFIXED_USER_HOME="$HOME/SeqDeckTest/Preferences"
```

SeqDeck refuses to start if this path leads into the library folder of the other identity,
for example the development app pointed into `~/Library/Application Support/SeqDeck/`, or
if it can't tell where the path leads.

## Documentation

- [User guide](docs/user-guide.md): installing, the library, editing, backups,
  limitations and troubleshooting.
- [Sequence comparison](docs/comparison.md) and
  [restriction analysis](docs/restriction.md): how the methods work.
- [Architecture](docs/architecture.md): how the code is organized.
- Design decisions on feature locations:
  [why locations are kept exactly as written](docs/adr/0001-feature-location-expressions.md) and
  [how features follow DNA edits](docs/adr/0002-feature-coordinates-under-dna-edits.md).
- [Test fixtures](Fixtures/README.md) and where they come from.
- [Third-party software and data](docs/third-party.md).

In the app, the Help menu has Keyboard Shortcuts and SeqDeck Conventions.

## Feedback and contributions

OpenAI Codex and Anthropic Claude contributed to the project documentation and the showcase above.

- Problems and suggestions are welcome as
  [GitHub issues](https://github.com/chasekayrouz/SeqDeck/issues).
- **Never attach sequences that aren't yours to publish.** Reproduce the problem with
  synthetic DNA or a public record and give its accession.
- Pull requests are read, but they are not merged on GitHub. Changes that are accepted
  arrive in the next release.

## License

SeqDeck is released under the [MIT License](LICENSE), Copyright (c) 2026 Chase Kayrouz.

It includes edlib and KSW2 (both MIT), and restriction-enzyme data and calculations derived
from Biopython 1.85 and REBASE (Biopython License Agreement). The source repository also
contains test data from NCBI GenBank, cara/plasmid (MIT) and UniProt (CC BY 4.0).
[Third-party software and data](docs/third-party.md) gives the details, the license texts
and the trademark notices.
