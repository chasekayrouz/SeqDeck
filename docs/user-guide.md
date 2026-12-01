# SeqDeck user guide

SeqDeck keeps your DNA sequences in a library on your Mac and lets you view, annotate,
edit, analyse and export them. It has no account, no server and no network code. This
guide describes SeqDeck 0.7.1.

Inside the app, **Help ▸ Keyboard Shortcuts** (⌥⌘/) lists every shortcut, and
**Help ▸ SeqDeck Conventions** explains coordinates, calculations and file handling in
detail. SeqDeck's menus call the library the *repository*; they are the same thing. Read
[Limitations](#limitations) before you trust SeqDeck with sequences you can't replace.

## Install

You need a Mac with Apple silicon. SeqDeck declares macOS 14 or later, but it has been
built and tested only on macOS 27. Older versions of macOS may work; nobody has checked.

1. Download the disk image of a release, named like `SeqDeck-0.7.1-macOS-arm64.dmg`, from
   [Releases](https://github.com/chasekayrouz/SeqDeck/releases). If no release is listed
   there yet, build SeqDeck from source as the [README](../README.md) describes.
2. Optional: if the release lists a SHA-256 checksum, compare it with the output of
   `shasum -a 256` on the downloaded file.
3. Open the disk image and drag SeqDeck to the Applications folder.
4. Open SeqDeck from Applications. A release download is signed with a Developer ID and notarized by
   Apple; macOS may ask you to confirm opening an app downloaded from the internet.

The first launch creates an empty library.

## Updating

1. Make a backup (**Repository ▸ Back Up to SeqDeck Backups**) and copy it to another
   disk. See [Backups and recovery](#backups-and-recovery).
2. Quit SeqDeck (⌘Q). Make sure no other copy of SeqDeck is still running.
3. Replace SeqDeck in Applications with the new version, then open it.

If the new version stores the library in a newer format, it first writes a complete
pre-migration backup to the library's Backups folder (its name starts with
`SeqDeck-pre-migration-`) and then upgrades the library. While it does this the window
says "Opening SeqDeck Library"; a large library can take a while.

Upgrades are one-way. An older version refuses an upgraded library with "This repository
was created by a newer SeqDeck" and changes nothing. Keep the pre-migration backup until
you are sure you won't need the older version.

## Uninstall

Quit SeqDeck and drag it from Applications to the Trash. Your library stays where it is,
so a later install opens it again.

To remove your data as well:

1. Make a backup and copy it somewhere outside the library folder if you might want the
   sequences later.
2. Delete the whole folder `~/Library/Application Support/SeqDeck/`, which also deletes
   the backups inside it. Don't delete only the database file: if SeqDeck finds what is
   left of a library (its Backups folder, window file, marker file or database sidecars)
   without the database, it opens in Recovery Mode instead of creating an empty library.
3. Optional: run `defaults delete com.chasekayrouz.seqdeck` to remove SeqDeck's
   preferences (`~/Library/Preferences/com.chasekayrouz.seqdeck.plist`): display
   settings, Favorites and the back-up-on-quit setting.

## Your library

### Where it lives

The library is a SQLite database in `~/Library/Application Support/SeqDeck/`. Finder
hides `~/Library`; use **Workspace ▸ Show Repository in Finder**, or see the path in
**SeqDeck ▸ Settings ▸ General**. The folder contains:

| Item | What it is |
|---|---|
| `repository.sqlite`, `-wal`, `-shm` | The library: sequences, features, history and original files |
| `Backups/` | Backups, pre-migration backups and safety copies (menus call it SeqDeck Backups) |
| `repository.workspace.json` | Which windows and tabs were open; disposable |
| `repository.initialized` | Marks that this library has been opened before |

Don't copy, move or replace these files while SeqDeck is running. A copy of a running
library can be incomplete. To get a copy, make a backup.

Favorites, display settings and the back-up-on-quit setting live in SeqDeck's
preferences, not in the library. Backups and bundles don't include them.

### Folders, Favorites, Scratchpad and Trash

The sidebar shows **All Sequences**, **Favorites**, **Repository Root**, **Scratchpad**,
**Trash** and then your folders. Folders can be nested. Drag sequences onto a folder to
move them, or use **Repository ▸ Move Selected Sequences…** (⇧⌘M). The New Folder button
at the bottom of the sidebar (⇧⌘N) creates a folder.

- **Favorites** are marked with the star in the sequence list.
- **Scratchpad** holds disposable sequences. They are real, versioned records, but All
  Sequences, the repository root and library search leave them out. Move one into the
  library with **Move to Library…**. **Discard Scratchpad…** moves all of them to Trash
  in one undoable step.
- **Trash**: **Move to Trash…** (or ⌫ in the sequence list) moves records there. They
  keep their folder, DNA and history, and **Restore** puts them back. SeqDeck has no
  command that permanently deletes a sequence; Trash is never emptied.
- A folder can be deleted (**Delete Empty Folder…**) only when it holds no sequences,
  including sequences in Trash, and no subfolders.

### Names and identity

Two sequences, or two folders, may have the same name in the same place. SeqDeck tells
them apart by an internal ID, never by name or position. The inspector shows a record's
ID, and folders with clashing names show the start of their ID after the name. Renaming
or moving a record keeps its DNA, history, ID and import date.

### Versions and history

Every saved change to a record's content adds a new version: renaming, annotation edits,
notes (edited in the inspector) and the DNA operations described under [Editing](#editing).
Moving a record to another folder or to Trash changes where it is, not its content, and
adds no version. Earlier versions never change, and the file you imported is kept byte for
byte.

- **Workspace ▸ Record History…** (⌥⌘Y) lists every version with its differences. **View
  Snapshot** opens an old version read-only; **Restore as New Version…** brings it back as
  the newest version. It also clears that record's Undo and Redo for the session
  (annotations, notes, topology and DNA), so to reverse a restore, restore the version
  before it in the same way.
- **Edit ▸ Undo** (⌘Z) works across the library during a session. Undoing a saved change
  to a record adds a version rather than removing one. The undo list does not survive
  quitting; after that, use Record History.
- **File ▸ Duplicate…** (⌘D) copies the current version into a new record whose history
  names the record and version it came from.

## Import

Use **File ▸ Import Sequences…** (⌘I), drop files on the window or on a folder, or open
a file with SeqDeck from Finder (which imports it too). Sequences go into the folder you
are viewing, or the Scratchpad if you are viewing that.

SeqDeck decides the format from the file's content:

- **SnapGene** `.dna` files, recognised by their header;
- **GenBank**, for text that starts with `LOCUS` (including ApE files);
- **FASTA**, for any other text.

Files are read in full before anything is stored. A single file with no warnings and no
duplicates imports directly. Otherwise a review lists every sequence with its format,
length, topology, features and any duplicates, and nothing is stored until you choose
Import. A duplicate is a record (including one in Trash), or another sequence in the
same import, with identical DNA; the review says whether the topology matches too.
Rotations and reverse complements are not detected. **Skip Duplicates** unchecks exact
matches. The checked sequences are stored together: if one fails, none is stored.

What import does to the text:

- Line endings are normalised, spaces inside the sequence are removed and letters are
  uppercased.
- Only IUPAC DNA letters (A C G T R Y S W K M B D H V N) are accepted. A file with
  anything else in its sequence, such as U, gaps or protein letters, is refused. Nothing
  is silently removed.
- RNA GenBank records, and CONTIG records without a sequence, are refused. A GenBank
  record whose sequence length doesn't match its LOCUS line is refused.
- The whole original file is stored once, byte for byte, even when you skip some of its
  sequences. **Export Original Source…** returns it.

**Topology.** GenBank takes topology from the LOCUS line and SnapGene from the file.
FASTA has no topology, so FASTA sequences are *Unknown* unless you choose Circular or
Linear in the review's Topology menu, or later with **Set Topology…**. Unknown-topology
records have no Plasmid Map, and restriction analysis treats them as linear.

**GenBank features.** SeqDeck keeps each feature location as written, with its order and
strand. One form is rewritten: on a 6,000 bp circular record, a range across the origin
written as `5000..200` is stored as the equivalent `join(5000..6000,1..200)`. Location parts
SeqDeck can't resolve, such as references to other records, stay in the inspector but
aren't drawn on maps. This is bounded parsing, not full INSDC conformance.

**SnapGene files.** SeqDeck reads the DNA, topology and features only. Primers, notes,
methylation and strandedness flags, segment names and other SnapGene data are not
imported; they stay in the stored original file. The review lists each skipped item. A
feature whose location can't be expressed exactly is skipped and named, never
approximated.

**Without importing.** **File ▸ Open Without Importing…**, or holding Option while you
drop files, opens FASTA, GenBank and SnapGene files in unsaved scratch tabs. **File ▸
New Scratch Tab…** (⌘N) starts one from pasted text. A scratch tab can be saved with
**Save to Library…** or **Save to Scratchpad**; scratch tabs are not reopened at launch.
**File ▸ Paste New Sequence…** (⌃⌘N) turns pasted FASTA, GenBank or plain DNA into new
records; Undo moves them to Trash.

**Bundles.** **File ▸ Import SeqDeck Bundle…** shows a preview first. Every checked
record becomes a new, independent record; bundles never merge into existing records.
Undo moves the imported records to Trash.

## Viewing

Open a record by double-clicking it or pressing Return. Records open in tabs. **File ▸
Quick Open…** (⌘P) finds a record by name. **File ▸ New Window** (⌥⇧⌘N), or
Option-double-clicking a record, gives a second window. SeqDeck reopens the windows and
saved tabs you left open when you quit.

The **View** menu chooses the layout: **Sequence Map** (⌘1), **Linear Map** (⌘2),
**Plasmid Map** (⌘3, circular records only) and **Map + Sequence** (⌘4). It also turns
tracks on and off: features and feature types, restriction sites, the complement strand,
translations, ORFs, the ruler, and on the Linear Map a GC plot and repeats. The same menu
shows or hides the inspector (⌥⌘I), the feature table (⌥⌘L) and the Digests panel
(⇧⌘E). Display options never change stored data; copy, export and analysis always use
the stored sequence.

**Finding things.**

- **Edit ▸ Find in Sequence** (⌘F) searches DNA exactly, with IUPAC codes, or with up to
  three mismatches or edits, on one or both strands. In Protein mode it finds a peptide
  in CDS translations and all six frames. A number jumps to that base, and text that
  isn't DNA finds features by name. ⌘G and ⇧⌘G step through matches.
- **Edit ▸ Go To / Select Range…** (⌘L) selects a range.
- **Edit ▸ Search All Sequences** (⌘K) searches the whole library by names and features,
  all text (including qualifiers and notes) or DNA sequence. **Find in Current Location**
  (⇧⌘F) searches the folder you are viewing.

## Editing

**Annotations.** **Workspace ▸ Annotate Selection…** (⌥⌘N) adds a feature;
**Edit Selected Annotation…** (⌥⌘E) edits one; **Edit Feature Boundaries** (⌥⌘J) lets
you drag feature ends. In the feature table you can delete, recolour or change the type
of several features at once. Some locations can't be edited: those that refer to other
records or can't be resolved, contain a between-base site (`^`), or mix `join` and
`order`. SeqDeck keeps them exactly and still lets you edit their name, type, colour and
qualifiers. **Annotate from My Library…** proposes features copied from exact matches in
your other records.

**DNA and topology** change only through six reviewed operations:

| Operation | Where |
|---|---|
| Edit DNA | **Workspace ▸ Edit DNA** (⌃⌘E), then **Review & Save…** (⌘S) |
| Set Origin | **Workspace ▸ Set Origin…** (circular records) |
| Reverse Complement | **Workspace ▸ Reverse Complement…** |
| Set Topology | **Workspace ▸ Set Topology…** (circular, linear or unknown) |
| Paste with Features | **Edit ▸ Copy with Features** (⌃⌘C), then **Edit ▸ Paste with Features…** (⌃⌘V) |
| Accept Changes | **Apply Accepted Changes…** in a comparison's Changes list |

Each one shows a review before anything is saved: the DNA change, the length before and
after, and what happens to every feature. Features after an edit move; features whose
bases are all removed are removed; features that are cut are trimmed and marked partial
(`<` or `>`); bases inserted exactly at a feature's end join it only if you tick Extend.
A feature SeqDeck can't move without guessing is blocked: remove it or cancel. Saving
creates one new version, and ⌘Z afterwards adds a version that undoes it. If the record
was changed elsewhere in the meantime, saving is refused and your draft is kept.

Records in Trash are read-only, and DNA operations need a saved record, not a scratch
tab. The rules for feature coordinates under edits are in
[ADR 0002](adr/0002-feature-coordinates-under-dna-edits.md).

## Analysis

**Translations and ORFs.** **View ▸ Translation** shows reading frames; **Show ORFs**
(⌥⌘O) marks open reading frames, with a minimum length and genetic code under **ORF
Options**. Both are display only until you choose **Annotate ORF as CDS…** from an ORF's
context menu. SeqDeck translates with genetic codes 1 and 11 only.

**Inspector values.** For a selected CDS the inspector gives protein properties
(molecular weight, pI, extinction coefficient) from the translation of the stored DNA;
for a contiguous selection of 8 to 60 bp, a melting temperature. Values are never saved.
Help ▸ SeqDeck Conventions gives the formulas and assumptions.

**Restriction analysis.** The Digests panel (⇧⌘E) offers 729 enzymes, each with one
fully specified double-strand cut. Choose enzymes, filter and sort them, and run a
digest. The virtual gel shows up to three sample lanes and one or two named vendor DNA
ladders; band positions are approximate. Digests and gels are temporary. The method and
its limits are in [Restriction analysis](restriction.md).

**Comparison.** **Workspace ▸ Compare Sequences…** (⇧⌘A) compares the open record with
up to 32 query sequences from FASTA or GenBank files, library records or pasted DNA. Choose
whole-sequence or partial-read intent; view one read (Pairwise) or all of them against the
reference (Multiple), with predicted protein effects. A comparison is temporary: closing
the tab discards it, and queries never become records. Accepting changes from it is a
reviewed edit (see [Editing](#editing)), not verification. Details are in
[Sequence comparison](comparison.md).

## Export

- **Repository ▸ Export GenBank…** writes the open record. **Export Original Source…**
  in a record's context menu writes the file you imported, byte for byte.
- **Repository ▸ Export Selection…** writes the selected bases as GenBank or FASTA.
  Features crossing an end are trimmed and marked partial; features that can't be placed
  are left out and listed before you save.
- **Edit ▸ Copy As** copies the selection as FASTA (⌥⌘C), reverse-complement FASTA, a
  location, protein, protein FASTA or rich text.
- **Repository ▸ Export Selected Sequences…** writes one multi-record GenBank or FASTA
  file, or the original files into a new folder.
- **Repository ▸ Export Folder…** and **Export Library…** copy your folder structure into
  a new or empty folder and add `manifest.json` and `manifest.tsv`, which list each
  sequence's ID, version and DNA checksum and each file's SHA-256 checksum. **Verify
  Export** re-reads the files against the manifest.
- **File ▸ Export Image…** writes PDF, PNG or SVG; **Edit ▸ Copy Image** (⌥⇧⌘C) copies
  it.
- **Repository ▸ Export as SeqDeck Bundle…** writes the selected records to one
  `.seqdeck` file, with current versions only or full history. A bundle holds at most
  100,000 records, 2,000,000 versions and 8 GiB. A folder's context menu
  offers **Export Folder as SeqDeck Bundle…**.

GenBank export writes the LOCUS line, DEFINITION, ACCESSION, VERSION, a comment with the
SeqDeck record name, the features and the sequence. It does not write other header lines
of the original file, such as SOURCE or REFERENCE; use Export Original Source for those.
If a record's DNA differs from what was imported, ACCESSION and VERSION are left blank
and the comment records the original as "Derived from", so a changed sequence never
claims a public accession.

Original files are exported whole. A bundle always includes each record's original
imported file, byte for byte, and so do **Export Original Source…**, the original-sources
choice of **Export Selected Sequences…**, and **Export Folder…** and **Export Library…**
while **Original sources** is checked, which it is by default. When several sequences came
from one file, that is the whole file, including sequences outside the folder or selection
and sequences you skipped at import. Check what a file contains before you share it, and
uncheck **Original sources** when you mean to share only the current records.
Exports never change the library, and SeqDeck refuses to write them inside
the library folder.

## Backups and recovery

A SeqDeck backup is a complete, standalone SQLite copy of the library, including original
files, history and Trash, made with SQLite's backup API. Backups never overwrite an
existing file.

- **Repository ▸ Back Up to SeqDeck Backups** saves one into the library's Backups folder;
  **Back Up Repository…** lets you choose where. **Show Backups in Finder** opens the
  folder.
- **Back up when quitting** (Settings ▸ General, on by default) makes a backup when you
  quit if the newest one is more than 24 hours old. Only backups you made in the library's
  own Backups folder count; a backup saved elsewhere, a safety copy or a pre-migration
  backup does not reset the clock, and an empty library is not backed up. If it fails,
  SeqDeck says so and you can still quit; **Skip Backup and Quit** skips a slow one. The backup icon at the
  bottom of the sidebar gets an orange dot when the last backup is over seven days old.
- **Verify Latest Backup** and **Verify Backup…** check a private copy of a backup file:
  SQLite integrity, the schema and every record, as a restore would. The backup file is
  never changed.
- **Restore Repository from Backup…** replaces the whole library. SeqDeck first checks a
  private copy of the backup (upgrading it if it came from an earlier version), then saves
  a safety backup of the current library (`SeqDeck-before-restore-…`), then replaces the
  library through SQLite's backup API. If the replacement fails, SQLite rolls it back. A
  backup from a newer version of SeqDeck is refused.
- **Restore Records from Backup…** copies chosen records out of a backup as new records,
  each with its complete history, without changing anything already in the library. It
  labels each record: missing from the library, identical, library has newer changes, or
  changed differently. Undo moves the restored records to Trash.

**Recovery Mode.** If SeqDeck can't open the library at launch, it shows a Repository
Recovery screen with the reason, **Restore from Backup…** and **Quit SeqDeck**. Restoring
from there first copies the damaged library files into a `SeqDeck-damaged-…` folder
inside Backups; if they can't be copied safely, it stops. SeqDeck never replaces a library
it can't open with an empty one.

**Backups accumulate.** SeqDeck never deletes a backup. Each one is a full copy of the
library, original files included, so the Backups folder grows; remove old backups yourself
in Finder when you no longer need them.

**Keep independent copies.** The Backups folder is on the same disk as the library,
unencrypted, so it doesn't protect you against losing that disk or this Mac. Copy
finished backup files, not the live library, to another disk regularly.

## Limitations

- **One copy at a time.** SeqDeck doesn't lock the library against a second running copy.
  Run one SeqDeck at a time, and quit older versions before you open a newer one. A newer
  version upgrades the library; an older copy still running could then write to it, leave
  it unopenable, and those writes would be missing from the pre-migration backup. A copy
  built from source and named `SeqDeck.app` uses the same library and counts as a copy.
- **Upgrades are one-way.** SeqDeck saves a pre-migration backup before upgrading the
  library. Older versions refuse an upgraded library.
- **Keep independent copies.** SeqDeck's backups are local, unencrypted and usually on
  the same disk as the library. Automated tests on temporary libraries cover failure and
  rollback paths. They do not establish behaviour under power loss, a full disk or failing
  hardware. Don't make SeqDeck the only copy of sequences you can't replace.
- **Recovery is narrow.** Recovery Mode replaces files by moving them. Damaged files that
  can't be read may need recovering by hand, outside SeqDeck. Don't run another copy of
  SeqDeck while recovering.
- **Not yet established:** long sessions, very large libraries, power loss and multiple
  displays. Memory use with chromosome-scale sequences has not been measured.
- **No permanent deletion.** SeqDeck has no command that removes a sequence for good: a
  sequence you import stays in the library, in Trash at worst, and backups made while it is
  there include it. Restoring the whole library from an older backup does replace the
  library, so sequences imported after that backup are no longer in it. When the library
  was open, they remain in the safety backup SeqDeck saves before the restore. A restore
  from Recovery Mode can keep only a copy of the damaged library files, which may not be
  readable.
- **Bounded parsers.** GenBank parsing is bounded, not full INSDC conformance. Locations
  SeqDeck can't resolve stay visible but read-only. SnapGene import reads DNA, topology
  and features only. FASTA carries no topology. Export carries the modelled metadata, not
  every original header line.
- **Translation** uses genetic codes 1 and 11 only. Translation exceptions are kept but
  not applied.
- **Comparison is not verification.** SeqDeck reads no chromatograms or trace quality and
  does no assembly. Accepting a change edits the record as a new version; it doesn't mark
  a construct as verified.
- **Restriction analysis** covers 729 enzymes, each with one fully specified
  double-strand cut. It does not model methylation, star activity or Type IIB behaviour.
  Virtual gels are approximate.
- **Undo** lasts for the session only; Record History is the permanent record.
- **Apple silicon only.** Only macOS 27 has been tested.
- **Out of scope:** primer design, CRISPR design, assembly, cloud sync or collaboration,
  and electronic lab notebook features.

## Troubleshooting

**"SeqDeck can't tell which library to open."** SeqDeck shows this and quits (exit status
78) when it can't be sure which library a copy owns: for example the bare executable from
a source build, a copy whose bundle identifier was changed, or a launch whose
`SEQDECK_DATABASE_PATH` points into another copy's library folder. Nothing is created or
opened. Use the released app, or give the copy a library of its own as the alert explains;
see the build instructions in the [README](../README.md).

**The Repository Recovery screen appears at launch.** Read the reason first. If it says
the repository was created by a newer SeqDeck, quit and install the newer version; don't
restore. If the library is damaged or missing, choose **Restore from Backup…** and pick a
backup.

**Files don't open in SeqDeck from Finder.** SeqDeck registers as an alternative app,
not the default, for `.gb`, `.gbk`, `.genbank`, `.ape`, `.fasta`, `.fa`, `.fas`, `.fna`,
`.ffn`, `.seq` and `.dna` files, so it doesn't take them over from another app. Use
**Open With ▸ SeqDeck**, or **Get Info ▸ Open with ▸ SeqDeck ▸ Change All…**. Opening a
file this way imports it; use **File ▸ Open Without Importing…** to look at a file
without storing it. SeqDeck owns the `.seqdeck` bundle type.

## Conventions

- Positions are one-based and inclusive: the first base is 1, and a range such as
  100–250 includes both ends. Internally SeqDeck counts from zero with half-open ranges;
  exported files use their own format's convention.
- On circular DNA, a range whose start is after its end crosses the origin.
- A cut is a bond between two bases. A map label such as "EcoRI (396)" names the base
  before the top-strand cut.
- Feature locations (`join`, `order`, `complement`, partial ends) keep their order and
  strand. SeqDeck never flattens or guesses them. See
  [ADR 0001](adr/0001-feature-location-expressions.md).
- Ambiguity codes are stored as written. A stored ambiguous base matches a search or a
  recognition site only when every base it could be is allowed.
- Translations are derived from the stored DNA. A `/translation` in the file is kept
  separately, and a ⚠ marks disagreement.

How SeqDeck is built is described in [Architecture](architecture.md). Licences for
SeqDeck and its third-party components are in [LICENSE](../LICENSE) and
[Third-party notices](third-party.md).
