# Architecture

This is SeqDeck's technical reference: how the application is divided, how the library is stored, validated and recovered, and how each subsystem behaves. Feature coordinates follow the [feature-location decision](adr/0001-feature-location-expressions.md) and the [DNA-edit decision](adr/0002-feature-coordinates-under-dna-edits.md), and library opening follows the [library-ownership decision](adr/0003-library-ownership-and-upgrade-consent.md); comparison methods are described in [comparison](comparison.md) and restriction analysis in [restriction](restriction.md). User-facing limits are listed in the [user guide](user-guide.md#limitations).

## Native application and boundaries

SwiftUI provides the window, sidebar, repository table, toolbar, dialogs and inspector. AppKit provides a visible-row nucleotide canvas, native panels and menu dispatch. Swift Package Manager builds `SeqDeckCore`, `SeqDeckApp` and Swift Testing tests. macOS 14+, Swift 5 language mode, statically bundled Edlib and KSW2 C/C++ dependencies and no server.

The sequence view, the linear and plasmid maps, and the split view that shows a map beside the sequence share each open `DNARecord`, canonical `FeatureLocation.segments`, selected feature/interval and one in-memory restriction analysis keyed by record ID, DNA checksum and topology. `SeqDeckCore` owns the bundled enzyme definitions, site search, map feature plan, cutter count semantics, fragment calculation and gel scale. `SeqDeckApp` owns map drawing, hit testing, panel state and temporary digest workspace. Restriction analysis stores nothing in SQLite. Analysis runs off the main actor after a record opens; redraws and view switches consume the cached result. A successful repository restore discards all analysis snapshots before records reload.

- **SeqDeckCore:** immutable Sendable values, strict FASTA and bounded GenBank parsers, `Repository` actor, schema/migration definitions, recovery validation, lightweight workspace serialization and private SQLite adapter. No UI frameworks and no networking.
- **SeqDeckApp:** main-actor observable state, views, native dialogs and an explicitly observing `Commands` type. Calls async repository methods. SQL/parsing/backup work runs on the repository actor, outside the UI thread; mutations and recovery transfers do not suspend midway.
- **SQLite:** OS library, bound parameters, checked return codes, finalized statements, foreign keys, WAL, synchronous FULL, five-second busy timeout (one second for the exclusive check at open) and trusted schema disabled. No ORM.

The repository scene mounts an opening view while its `LibrarySession` opens the selected
database off the main actor. The session owns one task and shares the resulting
`Repository` actor with every window, including windows restored from the sidecar.

### Opening a library

Two guards with different lifetimes protect a library: a lock file held for the life of
the process, and SQLite exclusivity held only while an existing library is checked and,
with approval, upgraded. The reasons are in the
[library-ownership decision](adr/0003-library-ownership-and-upgrade-consent.md). An open
runs in this order:

1. **Lock file.** After choosing the library (below) and before SwiftUI creates the app,
   `SeqDeckLauncher` calls `LibraryLock.acquire`. The lock file is named after the
   database with `.lock` in place of its extension (`repository.lock`). It lies beside the
   database and, for a database path that is a symbolic link, also beside the file the
   link leads to. Each is opened with `O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC`, an
   exclusive `flock` that never waits. It must be a regular file with one link that is
   empty or contains exactly one complete process ID and version record. The
   launch writes `SeqDeck <process ID> <version>` into it and keeps the descriptor open
   until the process exits, also in Recovery Mode; the kernel then releases the lock, even
   after a crash. A held lock is refused with "This library is already open.", any other
   failure (a volume that can't lock, an unrecognized file, a database whose own name ends
   in `.lock`) with "SeqDeck could not lock this library."; both exit with status 78 before
   a session exists. The file is never deleted, because a new file at the same name would
   be a separate lock. Its text is diagnostic only. Opens, retries, upgrades and recovery
   recheck the lock files and the resolved path, device and inode of the existing database.
   A link that now leads to a different database shows "Check this library again."
2. **Inspection.** `Repository(url:upgrade:)` first refuses the missing-database evidence
   described under unopened recovery. For an existing database with neither `-wal` nor
   `-journal`, `SQLite.standaloneProbe` takes SQLite's own shared and then exclusive lock
   on the main file through its VFS, on a handle that has read nothing (retrying up to 20
   times, 50 ms apart; still busy is `LibraryOpenError.inUse`). Holding that lock, it
   confirms that both sidecars are still absent and reads the format through an
   `immutable=1` read-only connection, which creates no sidecar. A format that needs an
   upgrade without a matching approval stops there with `upgradeRequired(from:to:)`. With a
   `-journal` but no `-wal`, the format is read through a plain read-only connection, which
   cannot replay a hot journal just to ask for approval. A library with a `-wal` goes
   straight to the next step.
3. **Exclusive check.** `SQLite.exclusiveGate` opens a read-write connection with
   `locking_mode = EXCLUSIVE`, a one-second busy timeout and
   `SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE`, then runs `BEGIN EXCLUSIVE` and `ROLLBACK`. Success
   means that no other connection holds a conflicting SQLite lock at that moment. In
   WAL mode an open connection that has read keeps such a lock, so even an idle reader is
   found; in rollback mode an idle connection holds none. In WAL mode the exclusive
   connection keeps its WAL index in its own memory instead of `-shm`, and it does not
   checkpoint when it closes, so declining an upgrade leaves even a WAL left by a crash as
   it was. In rollback mode exclusive locking mode keeps the write lock after the rollback.
   `SQLITE_BUSY` becomes `inUse`.
4. **Consent and upgrade.** On the gate the format is read again and must match the
   approval exactly: a current library takes `.refuse`, an older one
   `LibraryUpgrade.approved(from:)` with its own format. A mismatch either asks again for
   the format now present or, when no upgrade is needed any more, ends as `libraryChanged`.
   The gate records the file's identity (device and inode of SQLite's resolved main file,
   with `SQLITE_FCNTL_HAS_MOVED` confirming the name still leads to it) and runs
   `Migrations.apply` on the same connection, so the pre-migration backup and the upgrade
   happen under exclusivity. Then the gate closes. Once saved, the backup remains even if
   migration or the next open fails. Versions made for an older library format refuse an
   upgraded library.
5. **Session and identity check.** The session connection opens with the recorded identity
   and refuses (`libraryChanged`) if the path now names another file, before any pragma
   reads a page. In one read snapshot it requires the current format and validates all
   history and projections (`RepositorySnapshots.validate`) on this connection, then
   switches to WAL and reads once so the linked SQLite creates the sidecars. Busy after an
   upgrade becomes `inUseAfterUpgrade`, whose message says the backup and upgrade are done.

A new library (no database and no evidence of an earlier one) is created by a read-write
connection that refuses to continue if another program stamped a `user_version` or
`application_id` into the file between the check and the open. It is initialized through
`Migrations.apply` from schema 0, which needs no approval, and switched to WAL.

**After a failed open.** Before `LibrarySession` shows Recovery Mode, it calls
`Repository.requireUnopenedFilesIdle`. With `fcntl(F_GETLK)` it asks the kernel whether
another process holds SQLite's lock bytes on the database (pending, reserved and shared:
512 bytes from `0x40000000`) or the WAL-index lock bytes of `-shm` (bytes 120 to 128),
without taking any lock. If one does, the app shows the in-use screen instead of Recovery
Mode. This runs only once all of the session's own SQLite handles are closed: POSIX locks
belong to the process, and closing any descriptor on the same file would release them.

**States and approval.** `LibrarySession.OpenState` adds `awaitingUpgrade(from:to:)`,
`inUse` and `libraryChanged` to loading, ready and failed. `ContentView` shows each as a
startup decision with **Quit** (also Esc) and one action: **Upgrade Library** or
**Try Again**. `continueOpening(_:)` accepts an approval only when its `from` equals the
format on screen, and Try Again only from the in-use and changed states, so a delayed
press cannot approve a different decision. `Repository(url:)` defaults to `.refuse`; the
upgrade button is the only source of an approval for a live library, and the startup
acceptance driver presses that button. Quitting at the prompt runs no quit backup and
writes nothing to the library. Restore, unopened recovery, backup verification and
selective restore upgrade only private copies (`RepositorySnapshots.upgradePrivateCopy`)
and never ask.

**Limits.** Versions before 0.8.0 ignore the lock file. An older copy started during an
upgrade, or an older copy of the same library format started after a new copy, is not
stopped. A program that has opened the file but holds no SQLite lock passes the exclusive
check. Hard-linked database files, a replaced or deleted lock file and network volumes are
outside what the lock protects. Recovery's final lock check is a point-in-time check.
Tests of these guards used local volumes and did not run an older app alongside 0.8.0. The
[user guide](user-guide.md#limitations) lists the user-facing limits.

### Choosing the library

The library is chosen before SwiftUI creates the app. `SeqDeckLauncher` passes the bundle
identifier, environment and arguments to the pure `LibraryLocation.resolve`. A harness's
`--smoke-test <dir>` wins over `SEQDECK_DATABASE_PATH` for both the database and its
private defaults suites; an empty `SEQDECK_DATABASE_PATH` counts as absent. The folder must
follow `--smoke-test` directly: a flag that comes last, or is followed by an empty argument
or another flag (anything starting with `-`), is refused for every identifier rather than
ignored. Harness behaviour (`AppModel.isHarnessRun`: quitting without prompts and without a
quit backup) follows the resolved launch, so only a valid `--smoke-test <dir>` turns it on.
Otherwise the exact identifier
`com.chasekayrouz.seqdeck` opens `Application Support/SeqDeck/` with standard defaults,
and an identifier ending in `.development` opens `Application Support/SeqDeck Development/`
with private suites. Any other identifier, or none, is refused: an alert names the reason
and the process exits with status 78 before a session, library file, sidecar, Backups
folder or library defaults suite exists. A database and initialization marker that identify
the same file, or a marker link whose destination cannot be checked, are refused before
launch. For a new database the marker check uses the volume’s case sensitivity.
Sessions created in code take an explicit path.
Every chosen (explicit, `--smoke-test` or `SEQDECK_DATABASE_PATH`) or default path is then
checked against both user libraries' folders under the launch's Application Support folder
and the account's real one from `getpwuid`, which `CFFIXED_USER_HOME` does not move (a
redirected launch without it is refused). It opens only if every library it reaches belongs
to the identifier, and a `--smoke-test` may reach none. The check runs only `stat`, `lstat`
and `realpath`. An existing library folder matches by device and inode, whatever the
spelling (case, Unicode form, symbolic links, the `/System/Volumes/Data` firmlink); one not
yet created matches by its case- and normalization-folded name under its root. Checked are
every ancestor of the folder that will hold the database, sidecars, lock file and Backups,
and of where an existing database, sidecar, lock file or Backups entry leads, including a
hard link to a library's database or lock file. For a database that is a symbolic link,
the lock file beside the file it leads to is checked as well. `..` follows symbolic links
rather than folding lexically, the lexically folded spelling is checked as well, and a link
that leads nowhere or a `.`/`..` below a missing folder is refused.

`scripts/build-app.sh` builds `dist/SeqDeck-Development.app` unless its optional argument
names another destination. Every bundle it builds gets the identifier
`com.chasekayrouz.seqdeck.development`, except one named `SeqDeck.app`, which gets the exact
identifier `com.chasekayrouz.seqdeck`. The script refuses to replace a running bundle.
Automated workflows pass an explicit temporary library.

Each window mounts its normal workspace once its saved tabs and catalog have loaded.
Open failure leads to Recovery Mode, unless another process holds the library's SQLite
locks (see above). Finder and Dock open requests wait for a ready window, including across
explicit recovery, then enter the import review flow.
Quit during startup waits for the open to finish and honors the library’s backup-on-quit
preference; at the upgrade prompt no library is open, so quitting makes no backup.
Workspace loading and queued Finder imports resume if the user cancels quitting.

### Update check

`SeqDeckApp/UpdateNotice.swift` holds SeqDeck's only network code; `SeqDeckCore` has none.
`UpdateEligibility` allows automatic checks only for the exact identifier
`com.chasekayrouz.seqdeck` with standard preferences (no `SEQDECK_DATABASE_PATH` or
`--smoke-test`) whose own signature meets a Developer ID requirement for the publisher's
team, checked by `SecCodeCheckValidity` without network access. Other copies keep no check
history and check only from **Check for Updates…**. This command is available when the
active library workspace can display the answer and the first-run note is out of the way.
Automatic checks start only once a
repository workspace appears (never at the upgrade prompt, on the in-use screen or in
Recovery Mode) and the one-time note has been acknowledged; then at most once per 24 hours
from the last attempt, with no retry. `AppcastFetcher` requests the feed with an ephemeral
`URLSession` configured without cookies, cache or credential storage and with 10-second
timeouts. The initial GET and each redirected GET use the same app-supplied headers. Redirects
must use HTTPS and name either `github.com` or `release-assets.githubusercontent.com`.
The feed size limit is 32 KiB.
`UpdateRelease.parse` accepts UTF-8 RSS 2.0 without a DTD and with exactly one item: the
build, version and minimum macOS in the Sparkle appcast elements (`version`,
`shortVersionString`, `minimumSystemVersion`), SeqDeck's own `libraryFormat`, and a `link`
that must equal the release page of that version. No feed field supplies a URL:
**Download…** opens the release page built from the version. A release is offered when its
build exceeds the running build and this Mac meets its minimum macOS. SeqDeck downloads
nothing but the feed, installs nothing, and does not include Sparkle.

## Released schemas and current schema v4

`RepositorySchema.createV1` preserves the original released DDL. `PRAGMA user_version` is authoritative; unsupported/newer versions fail without resetting data.

- `folders`: UUID primary key, parent foreign key, label, creation timestamp.
- `imports`: UUID, filename, exact source BLOB, source SHA-256, import timestamp.
- `records`: UUID, folder/import foreign keys, label, original header, normalized DNA, checked length, SHA-256, topology, creation and soft-deletion timestamps.

Root records have a null folder. The v1 foreign keys use RESTRICT. Nonempty IUPAC DNA and matching length are constrained in SQL. Source bytes are intentionally retained in addition to normalized DNA. All import files validate before a single batch transaction; failed inserts roll back imports and records together.

Names are versioned labels. Rename appends a full version and updates the current projection; record move changes `folder_id` and ends any Scratchpad membership; folder move changes only `parent_id`. These operations never rewrite DNA, original provenance or record creation/import timestamps. Moves/renames/deletions use transactions, including cycle and existence checks. Batch moves roll back if any ID/destination is invalid. Folder deletion refuses direct records (including Trash) or subfolders. Trash/restore only changes deletion timestamps.

Duplicate sibling folder names are supported, and no migration renames existing folders. UI paths add short UUID suffixes to ambiguous sibling labels; IDs remain picker/operation values. Path strings are presentation/search values, never identity.

## Record versions

Schema v3 adds `record_versions`, `version_features` and `record_heads` without changing
released v1/v2 DDL. `SequenceRecord` represents enduring UUID identity, import provenance,
organization and Trash. `RecordVersion` has an independent UUID, per-record increasing number,
predecessor, saved timestamp and operation kind. Each immutable full snapshot includes name,
DNA, topology, original header, modeled metadata, ordered features and, from schema v4,
free-text record notes. Logical feature UUIDs persist across snapshots; `(version_id, feature_id)`
is the historical storage key.

The composite head foreign key enforces version ownership. Append/latest-head triggers enforce
linear history; validators require exactly one head per record, contiguous numbering and
predecessors, valid restore origins and complete checksummed content. SQL triggers reject version
and historical-feature updates/deletes, replacements and late feature additions. Snapshot feature
rows are inserted before the sealing version row using a deferred foreign key, within one transaction.

The `records`, `record_metadata` and `features` content columns (and, from schema v4,
`record_notes`) are a **current-content projection** for catalog/search compatibility. Version snapshots are authoritative.
`record(id:)` loads the current version in a coherent read transaction and verifies equality with
the projection; startup/backup/restore validates all history and the current projection. Every
content write appends its snapshot and updates the projection/head in one `BEGIN IMMEDIATE`
transaction. Projection damage fails closed, never auto-repairs from history. Folder, Trash,
original import bytes and record timestamps remain record-level and do not create versions.

New imports begin at version 1 with kind `import`. Upgrades from v1/v2 give every existing record,
including Trash, exactly one `migration` baseline of its current state. Its version timestamp is
the migration time; existing record/import timestamps and retained bytes/checksums stay unchanged.
No lost history is reconstructed. Both normal startup and private restore candidates use the
same migrations and pre-upgrade backup gate.

Committed rename and annotation create/edit/delete append versions; exact no-op saves do not.
Annotation forms bind their expected current-version ID in addition to session epoch/revision.
Rename sheets capture the catalog head; immediate programmatic rename commands may resolve
the head inside the transaction. Session annotation Undo/Redo is transient, but each committed
Undo or Redo appends an `undo`/`redo` version; native text Undo is unaffected. A local rename
preserves annotation Undo ownership; external writes invalidate it. `restoreVersion` copies an
owned historical snapshot into a new latest version with a restore-origin link and invalidates
session annotation history. Record History is the only restoration UI; see below.

DNA SHA-256 is distinct from the complete content SHA-256, so versions that differ only in name,
annotations or notes can be recognized as carrying identical nucleotides. No verification status
is assigned or propagated.

## Recovery and migration gate

`SQLite.copyContents` wraps the [SQLite online backup API](https://www.sqlite.org/c3ref/backup_finish.html). A single `backup_step(-1)` copies a consistent snapshot; `backup_finish` is always called. SQLite commits a completed destination transfer or rolls back an incomplete one. The actor serializes app operations during copying. Another writer's lock may cause a bounded failure, reported to the user.

**Backup:** copy into a private staging directory beside the chosen destination, convert that closed snapshot to DELETE journaling so it is standalone, validate it, then publish without overwriting existing files. Filenames contain reason, UTC time and a collision-resistant suffix. Failed publication removes staging, not an existing destination. Internal snapshots live in `Backups/` beside the live database. Manual destinations are selectable; default-directory backup is a separate one-step command. Backups include all repository tables/Trash/provenance, but not transient UI preferences or application binaries.

**Restore:** open the candidate read-only and use the backup API to freeze it privately, avoiding validation/replacement races with the original candidate. Before touching current contents, validate the frozen snapshot:

1. Supported version and full SQLite `integrity_check`.
2. Released table/index DDL, rejecting unrelated schemas, extra triggers/views and changed constraints.
3. Foreign keys, folder references and cycle-free hierarchy.
4. Retained source checksums and every DNA checksum, length, alphabet, topology and reference.
5. From schema v3, every record's version history and current projection; from schema v4, operation records (including DNA replay), origin links, the library identity and Scratchpad membership.

For a supported older candidate, migrate this private snapshot through the same backup gate, validate the current schema, and close it as a standalone file. The selected backup is never migrated in place. Both normal and unopened recovery follow this path; unsupported future schemas are rejected. Then create a safety snapshot of the current repository and transfer frozen contents into the existing live SQLite connection. No filesystem replacement of an open database or manual WAL deletion occurs. A failed transfer is rolled back by SQLite and the safety snapshot remains available. The UI invalidates in-flight tab loads, clears prior sequence snapshots and reloads valid tab IDs after successful recovery.

**Unopened recovery:** startup validates existing repositories and shows the error, restore picker and Quit if open fails. A missing file enters Recovery Mode when an initialization marker, workspace sidecar, Backups directory or leftover `-wal`, `-shm` or `-journal` file identifies an existing library. `Repository(url:)` itself never creates a database beside a leftover `-wal`, `-shm` or `-journal`, or opens a zero-length database file beside one, since SQLite would then delete the WAL and its uncheckpointed changes. It refuses a database path that is a symbolic link whose destination it can't find, since SQLite could create that destination and use its folder's sidecars. It also refuses an unversioned file whose header is in WAL mode: SeqDeck switches a new library to WAL only after creating its schema, so such a file is an older library whose content lived in a `-wal` that is now missing, and initializing it would reset that library. A genuinely new library initializes the current schema. Emergency restore runs off the main actor and uses the same candidate snapshot and full validator. It copies and byte-verifies the closed damaged database plus existing WAL, SHM and rollback-journal sidecars to a unique `Backups/SeqDeck-damaged-…/` directory before moving them aside. When the database path itself is a symbolic link, SQLite used the file it finally leads to and the sidecars beside that file, so the evidence directory has two parts: `destination/` is the independent byte evidence, regular-file copies of that database and its existing `-wal`, `-shm` and `-journal` under their own names, read through any links; `link/` keeps a copy of the database link itself with its destination text (an absolute one still points at the original destination) and regular-file copies of any `-wal`, `-shm` and `-journal` beside the link, which are moved aside with it. A database link that does not reach a regular file within 32 links, or that the system's own resolution, which SQLite uses, does not reach as the same file (folder links count toward the same limit), is refused before any evidence directory is created or anything is moved, as is a database path whose own entry cannot be checked, and every copied file must resolve to a regular file before it is opened. It moves the validated standalone snapshot into place and reopens it; ordinary move/open errors attempt rollback to the held originals. A failed or unreadable evidence copy stops before replacement. For a linked library the snapshot is installed at the requested path, replacing the link with a regular file, and the destination's files are left where they are. Before it creates its `.seqdeck-recovery-…` staging folder, and again immediately before the first move, recovery asks the kernel with `fcntl(F_GETLK)` whether another process holds SQLite's lock bytes on the database or its `-shm`, and refuses (`inUse`) if one does. After the restored library opens, the staging folder holding the moved originals is deleted only once those files are shown to be idle; the check compares file identities first, so it never opens and closes a descriptor on the live files and drops the session's own locks. Rollback checks the installed snapshot’s device and inode before moving its files. If the snapshot has been replaced, the files now at the active path stay there. When these checks fail or rollback finds files in use (`recoveryInUse`), SeqDeck keeps the staging folder and reports its path. These are point-in-time checks, and the path does not claim atomicity across all file moves or power loss.

Manual/candidate snapshots get full validation. Safety and pre-migration snapshots require SQLite integrity and preserve contents as they stand; they intentionally do not require valid biological checksums, so a valid backup can repair logical checksum damage while retaining the damaged evidence. If damaged active files cannot be copied/read for emergency preservation, restore stops without replacing them.

`Migrations.apply` is the only production migration entry point. It refuses an existing schema unless the caller passes an approval for exactly that schema (`upgradeRequired`); for a live library the approval comes only from the upgrade prompt, and the private-copy upgrade used by whole and selective restore, recovery and verification approves its own copy. It checks that all steps exist, creates a recoverable pre-upgrade snapshot for every existing schema, and only then runs migration steps/version bumps in a transaction. Backup failure blocks migration; failed DDL rolls back and leaves the pre-upgrade copy. An empty new database can initialize the current schema without a backup; nonempty unversioned databases are rejected. Schema v2 adds metadata/features without changing v1 tables or existing records. The gate validates the existing schema after preserving its snapshot, then validates the upgraded schema, including all history and projections, inside the migration transaction before commit. Tests materialize `Fixtures/released-v1.sql` (frozen released DDL plus synthetic data) and exercise startup/restore, injected post-migration validation failure and blocked backup creation; frozen synthetic `Fixtures/released-v2.sql` and `Fixtures/released-v3.sql` cover the later upgrades. The original v1 DDL remains unchanged, and each released schema has its own validator branch.

**Limits:** no power-loss, disk-exhaustion or failing-hardware guarantee beyond SQLite's documented behavior and the specific tested failures. The tests include a page-limit failure during a transfer and writer-lock rejection; they do not inject OS crashes. Backup publication does not separately fsync the parent directory. Backups are unencrypted; automatic safety copies share the same disk and have no rotation. There is no scheduled backup or offline repair wizard, and other processes are detected only through the lock checks described above, not coordinated with. Never copy an actively changing database file as a backup. Retain independent copies on another destination for disk-loss recovery.

## Workspace and immutable tabs

Tabs contain verified immutable sequence snapshots. Closing a tab never alters repository data. Rename/move reloads snapshots through the actor so labels and paths stay current while IDs/DNA remain unchanged. Restore also reloads by ID, resets selection/canvas state and drops missing references.

The per-library `repository.workspace.json` sidecar stores an ordered list of windows. Each entry records its location, ordered saved tab IDs, active ID and inspector visibility. Writes are atomic. A window closed while the library is opening, or in Recovery Mode, leaves the saved list as soon as the library opens, even if Quit is waiting for that open; a failed open leaves the sidecar untouched, because it is evidence of an existing library. A legacy single-window sidecar opens as one window. No nucleotide payloads are stored in it. Corrupt/unknown preference versions fall back to defaults; stale IDs are silently dropped. Checksum failures for existing records are surfaced, not treated as missing records. Preferences are independent of repository schema and are not included in backups. A test app can use a different database path without sharing preferences with the user's library.

Normal launch and LaunchServices document opens use one primary window scene. New Window and restored secondary workspaces use separate scenes identified by UUID. All windows share one `LibrarySession`, repository actor and saved Undo history. Windows displaying the same saved record version share its base and feature selection. Each window has its own tabs, library row selection, searches, comparisons and sheets. A commit refreshes affected snapshots in other windows. Opening Edit DNA for a record with an existing draft focuses its window. Repository commands follow the focused repository window. Close checks that window for unsaved work, and quit and full restore check every window. While a full restore runs, notes are read-only, and neither Edit DNA nor a sheet that takes typing (New Scratch Tab, editing a scratch tab, the annotation editor, Set Origin, a comparison's Paste Sequence and Add from Library, Quick Open, Go To) can start in any window, because the restore resets every window's drafts and sheets. The same sheets stay closed once Quit is approved. Restore, quit and close treat any sheet that takes typing as open as soon as it is requested, before it is shown. Exports (GenBank, FASTA, original sources, selected sequences, Export Selection, images, Copy Image and bundles) do not start during a full restore, a quit backup or once Quit is approved, nor while their own window is busy or after it closes: their menu items are disabled, and one chosen anyway says why and writes nothing. A full restore also refuses while any window is writing an Export Selection. Unsaved drafts and scratch tabs stay in memory.

Comparison uses immutable DNA and topology snapshots and writes nothing. Accepting a reviewed change is a separate, versioned edit: it creates a version and records the supporting read evidence with the edit. It is not verification.

## Search and scale

Queries use a recursive CTE to derive current full folder paths, then bound literal substring matching over record name, original header, source filename, path and feature label/gene/standard-name/product. Root records are labeled `Repository root`. Folder, deletion and name indexes are those of v1, and there is no full-text index. Feature lookup uses the `(record_id, ordinal)` unique index.

⌘K switches to global non-Trash search while preserving location; ⇧⌘F switches to current location. All Sequences means all non-Trash records, root means unfiled records, folders mean direct children, and Trash is separately scoped. Results show paths; Show Containing Folder returns to browsing. Search is debounced by 120 ms, async, and uses refresh generations to reject late results. SQLite case folding is ASCII-oriented. Nucleotide motif search is separate from repository search; see the navigation boundary below.

Catalog reads fetch metadata only. The native table virtualizes rows; the canvas renders visible nucleotide rows. Each tab loads its own DNA. Queries return every matching summary; there is no pagination or streaming. Import reads each selected file into memory; validation reads one sequence/source blob at a time.

Library DNA search uses the same length limits as Find in Sequence, including linear gapped
matches whose query is longer than the record. Library annotation proposals compare literal
DNA, including ambiguity symbols; a feature without an unambiguous 12-base seed uses exact
search. Only explicitly circular sources can supply a contiguous origin join. Duplicate
suppression recognizes equivalent complete contiguous spans split into adjacent join pieces;
it does not rewrite or flatten stored locations. Bulk numbering refuses integer overflow in
the preview before any rename is applied.

## Portable export

Every user-chosen export destination (sequence files, original sources, current GenBank, selections, images, library exports and bundles) is refused if it resolves, after following symlinks, inside the library folder that holds the live database, its WAL, workspace and backups.

`Repository.fasta(ids:)` reads checksum-verified records in caller order and emits current labels with exact normalized stored DNA, wrapped at 80 bases. The app orders selected IDs by the displayed catalog and uses a native save panel. `originalSource(recordID:)` retrieves the retained import BLOB and verifies its checksum; the app proposes its original filename in a save panel. Bulk Original Sources writes the retained files for the selected records. Current-record GenBank export is described below. Export changes no repository state.

## Biological conventions and tests

FASTA establishes neither topology nor annotations. Preserve ambiguity codes. GC counts literal G/C against the full selection length. Internal ranges are zero-based half-open; display is one-based inclusive. Tm is shown for unambiguous selections of 8–60 bp, using SantaLucia (1998) nearest-neighbour parameters with 50 mM Na⁺, no Mg²⁺ and 250 nM of each strand (`MeltingTemperature`; see Analysis below). Circular/compound features preserve expression order and strand, as described below.

`./scripts/swift.sh test` covers persistent mutations, recovery and failure paths in temporary repositories. `./scripts/smoke-test.sh` exercises real app state, renderers and native menus, then relaunches the app on the same temporary library to verify workspace restoration, recovery from a corrupted database and Recovery Mode for a missing one. The `scripts/*-acceptance.sh` drivers build the app and run longer scripted workflows, each on a fresh temporary library; most write their evidence under `dist/`. None of these opens a user library.

References: [Apple AppKit](https://developer.apple.com/documentation/appkit), [SQLite WAL](https://sqlite.org/wal.html), [SQLite PRAGMAs](https://sqlite.org/pragma.html).

## Features, GenBank and translation

Schema v2 adds `record_metadata(record_id, metadata_json, sha256)` and `features(id, record_id, ordinal, label, search_names, feature_json, sha256)`. Both reference records with explicit `ON DELETE CASCADE`; ordinal is nonnegative and unique per record. Trash retains rows; rename/move changes no biological fields. Feature UUIDs persist across reopen/backup/restore. Validation checks checksums, JSON decoding, IDs/ordinal/label/name projections, location bounds and equality with the parsed current expression. Existing v1 topology values remain untouched; GenBank supplies linear/circular when declared, and FASTA stays unknown unless the user declares a topology at import.

Canonical local spans are **zero-based, half-open**; source/display expressions remain **one-based, inclusive**. A single base `7` becomes `[6,7)`. `complement` reverses segment order and strand, so `complement(join(a,b))` traverses b then a in reverse. `join` permits codons across boundaries; `order` preserves separate ordered spans but is not translated. A circular origin-spanning join remains one feature and renders at both linearized ends. Between-base sites preserve zero-based flanking indices and are inspectable, not rendered as occupied bases. Partial endpoint flags and the exact `<`/`>` source spelling are retained. Unknown/remote/legacy uncertain expressions are explicitly unresolved; known local subexpressions may still draw, but no translation is invented for a partially unresolved expression. See the [feature-location decision](adr/0001-feature-location-expressions.md).

The GenBank reader separates record framing, fixed feature columns, stateful quoted qualifier continuation and recursive location parsing. It supports multiple `LOCUS`/`//` records, explicit `ORIGIN` DNA, wrapped definitions, accession/version, topology, arbitrary feature keys/labels, repeated/flag qualifiers, escaped quotes, and multiline translations. Exact source bytes/filename are retained once per imported file; feature provenance identifies source record/feature order. ASCII case/group whitespace and ORIGIN line numbers are normalized, never DNA content. Declared length and numbered-line offsets must match. Files are parsed before anything is stored: in the import review a file that fails to parse is reported and stores nothing, and the checked records of the readable files are then inserted in one transaction, so a failure during the insert stores none of them. An import without a review is one transaction over all selected files.

GenBank import accepts descending local ranges only on explicitly circular records: `a..b`
with `a > b` becomes `join(a..length,1..b)`. Complement/compound nesting, endpoint
fuzz markers and qualifiers are preserved; the new origin boundaries are exact.
Only affected current location text is normalized, keeping it consistent with the
stored expression for strict validation and export. Original file bytes retain the
source spelling. Linear/unknown-topology descending ranges and out-of-bounds local
coordinates still fail; remote/unresolved expressions are not interpreted using local topology.

Visible annotation labels prefer `/label`, `/gene`, `/standard_name`, `/product`, then feature type. `/note` remains in ordered qualifiers and the inspector. A presentation accessor also suppresses note-derived labels stored by earlier v2 imports without rewriting feature JSON, checksum, UUID or source bytes. New imports persist the shorter fallback. Feature search projections on older records remain as stored; changing them would require a deliberate migration.

This is a deliberately bounded native parser, not a complete INSDC implementation. Mature alternatives such as [Biopython SeqIO](https://biopython.org/docs/latest/api/Bio.SeqIO.html) require a Python runtime. The implementation follows the [INSDC feature table](https://www.insdc.org/submitting-standards/feature-table/) and [NCBI sample record](https://www.ncbi.nlm.nih.gov/genbank/samplerecord/). RNA/protein records, CONTIG-only assemblies, missing terminators, bad DNA/lengths, invalid known bounds and malformed quotes are rejected. Remote accessions, `one-of`, legacy uncertain positions and other unsupported location syntax remain raw/unresolved, not fetched or guessed. Noninterpreted record headers remain in the exact original source. Large batches are read into memory.

CDS derivation follows [NCBI tables 1 and 11](https://www.ncbi.nlm.nih.gov/Taxonomy/Utils/wprintgc.cgi), including alternative complete initiation codons, `codon_start`, reverse complements and joined/circular traversal. Amino acids align at each codon's middle nucleotide in biological traversal, including reverse and split codons. An ambiguous codon resolves only when every nucleotide combination it represents encodes the same residue (GCN → A, TAR → stop); otherwise it is X. Initiation codons are never inferred from ambiguity. Partial biological 5′ starts suppress initiation inference; incomplete terminal codons are reported and omitted. Imported translation is preserved separately; comparison ignores a single terminal stop. The canvas explicitly shows DNA-derived residues; source disagreement is orange and explained in the inspector alongside both values. Unsupported genetic codes, `transl_except`, exceptions/slippage, pseudogenes, repeated translation/frame/code qualifiers and unresolved/order locations do not receive guessed translations; their source values remain inspectable. No translation is written back to the source.

The AppKit viewer precomputes a pure row/overlap-track/codon layout once per immutable snapshot. It binary-searches visible rows and draws only those rows. Feature hits derive from layout, independent of the last dirty rectangle. Arrows show direction; overlapping spans get separate tracks. Click a track or use the inspector's Features menu (including nonrenderable features) to inspect qualifiers/location/translations. Sequence selection/copy is read-only and shares the coordinate selection described below. `NucleotideView` derives UI-only rows from viewport width (ten-base increments), preserving the top visible base on resize. Translations are cached per immutable record; only row/track/site-label geometry is rebuilt. Non-CDS lanes do not reserve translation space. `SequenceScrollView` reports clip width; drawing visits visible rows. Selection remains nucleotide-index based.

`MoleculeMapView` retains the shared core segment plan and builds viewport-specific paths and packed labels in SeqDeckApp. Drawing, tooltip regions and hit testing share those paths. Circular lanes use positive radii with a larger scrollable minimum canvas for extreme overlap; linear content height includes restriction label tiers. There is no capped circular radius or fixed linear-view height. Imported ApE hex colors are read for presentation without rewriting qualifiers. Nearby circular site labels are grouped; every site retains its actual tick, and hover shows group members. Narrow labels can ellipsize; clicking/hovering reveals details.

Residues draw as property-colored codon boxes (one- or three-letter display), numbered at residue 1 and every tenth, with the initiation codon outlined and stops in red. Clicking a residue selects its codon, including a codon split by a join. Feature glyphs reflect stored location semantics without changing them. An arrowhead appears only on the biologically final piece of a directional feature. Rows that clip a feature leave flat edges, and partial (`<`/`>`) boundaries draw zigzag edges. `join` pieces connect with solid intron peaks and `order` pieces with dashed ones. Between-base sites draw as carets, and conventionally strandless types (for example `misc_feature`, `source` or `repeat_region` without `complement`) draw as boxes. Bases render one row at a time with kerning to the base cell, and display case and base coloring are View preferences that never affect copy or export. Pointer hover readouts (status line and hover cards for features, residues, sites and between-base markers) live in a small `HoverState` object outside `AppModel`, so pointer movement never republishes the workspace. Library, inspector and Digests pane sizes and table column choices are presentation preferences.

Appearance uses `AppAppearance` and UserDefaults, defaulting to Light when no choice has been stored, applied to native NSApp appearance and SwiftUI color scheme together. It is application UI state, separate from SQLite/workspace payloads; isolated libraries use a separate defaults suite. The app explicitly presents its registered SwiftUI repository window if launch restoration leaves no visible window.


## Comparison boundary

`SeqDeckCore/Comparison.swift` owns input parsing through the existing parsers, Edlib placement discovery,
KSW2 affine scoring/traceback through `AffineAlignment.swift`,
orientation/rotation candidates, explicit column mapping and summary semantics. It has no
Repository dependency or writes. `ComparisonSession` owns one reference snapshot, query
inputs, cancellable detached task, generation token and result selection per tab.
`SequenceComparison.analysisID` distinguishes reruns even when query IDs are reused.
`ComparisonCanvas` projects existing annotation segments and precomputes viewport rows;
scrolling draws visible rows. See [comparison](comparison.md) for engine tradeoffs,
coordinate definitions and limits.

Inspection selections, digest result/workspace/gel and comparison visibility are keyed
by record ID in AppModel. Switching tabs reads that tab's state without a view onChange
reset; closing/Trash drops its state and cancels its comparison. Successful repository
restore clears all analysis owners before snapshots reload.


## Annotation editing and GenBank export

Current annotation rows are a checked projection of immutable versions. `AnnotationEditing.swift`
provides repository actor create/edit/delete and per-record undo/redo. Each saved operation
runs in a SQLite transaction, verifies a complete expected feature head and immutable DNA
checksum, updates feature JSON checksums/search projections, and validates the new rows.
Annotation commits append full versions and replace current annotation projections. Original source BLOBs, DNA/topology/record timestamps stay intact.

An `AnnotationSnapshot` carries repository epoch and record revision. Session history records
the versions before and after each operation; Undo appends a version that reproduces the
earlier content, restoring feature UUIDs and ordering. BEGIN IMMEDIATE plus SQLite
data_version detects external commits before mutation; stale forms and histories fail
closed. In-memory history rolls back with failed SQL. Closing the last tab that shows a
record, successful Trash, any restore attempt or a detected external write invalidates
relevant history. Undo ownership is per record, never inferred from a view callback. The
same per-record stack also holds notes, topology and DNA operations. These session Undo stacks are not the durable version history; each committed Undo/Redo appends a version.

Feature `rawLocation` and edited qualifier raw text describe the **current** annotation.
Untouched expressions/qualifiers remain exact; original spelling is permanently recoverable
from the import BLOB. Provenance retains its import attribution and adds a SeqDeck edit marker.
Whole-list commits preserve unchanged imported features without reapplying stricter editor
entry rules; unchanged imported colors also survive label edits. Newly edited qualifier
values fold LF to spaces and refuse other control characters and Unicode line/paragraph
separators that cannot round-trip through GenBank.
Locations made only of local spans (a span, a circular origin join, or a join()/order() of
spans with complement on the whole or on pieces) are edited as segments. A location with
remote or unresolved parts or between-base sites, or one that mixes join() and order(), stays
read-only; its label, type, colors and qualifiers remain editable. CDS biological changes remove obsolete translation qualifiers,
retain their values as superseded-translation notes, and regenerate only supported derivations.
Exception-bearing CDS locations/frame/code cannot be changed. Unsupported derivations are
explicit, not guessed. No original import is rewritten.

`AnnotationEditor` owns disposable form values and commits once on Save. Fresh snapshots
invalidate canvas translation/layout caches, refresh catalog search and rebind the tab's
comparison to the new annotations. `GenBankExport` validates current model/text consistency, serializes current
features and modeled metadata, and rejects material unsupported locations or translation
conflicts before the save panel. Standard remote coordinates are retained; exotic unresolved
syntax is blocked. Nonmodeled original header fields are available only in original-source
export. Ordered repeated qualifiers and escaped quotes survive semantic reimport. Unbroken
long values may exceed conventional 80-column lines. `SafeExport` stages beside the destination
and uses atomic rename; ordinary write failures preserve the existing destination, without a
power-loss/disk-failure guarantee. Export needs no Python or other runtime.


## GenBank export names and Undo routing

GenBank export keeps the conventional fixed-layout LOCUS header for names that fit it. Names that cannot fit its
fixed name/length area (or contain spaces/non-ASCII) use `SeqDeck_` plus 12 hexadecimal SHA-256
characters of the full locus as a **technical export token**, not an accession or repository
identity. Full modeled locus and current record name are separate JSON strings in a version-1
`SeqDeck-Names` structured COMMENT. SeqDeck decodes both on reimport; Biopython exposes them under
`annotations["structured_comment"]["SeqDeck-Names"]`, which `scripts/genbank-interop.py` checks
for exported files. Stored record names, metadata and original source bytes are never rewritten
by export. Software that ignores the comment will display the short token. Short-name exports
use a `SeqDeck record name:` comment.

Some readers lose topology when an extended LOCUS line lacks the division and date fields, and
SeqDeck does not invent those fields. The fixed-layout token plus a
[structured comment](https://www.ncbi.nlm.nih.gov/genbank/structuredcomment/) keeps both names
and existing metadata portable. Names remain readable
in the comment, including escaped quotes/Unicode; values can exceed conventional line widths.
The token is not a uniqueness guarantee; UUID identity stays inside the repository.

The SwiftUI Edit commands observe AppKit focus and UndoManager notifications for
enablement and titles. A focused NSTextView/field editor always owns Undo/Redo via its native undoManager,
including an empty history (no fallback to saved history). With no text editor focused and no
sheet or modal panel open, an active Edit DNA draft owns them, then a scratch tab's own history;
for a library record, commands use the more recent of the record's checked content history and
the library Undo journal. Dispatch rechecks the
live responder rather than trusting cached menu state, and captures the record before scheduling
a saved operation. Undo routing adds no second text history and no key monitor. The annotation
sheet commits only on Save. Search and rename use the same native text route. Rename presents
an asynchronous NSAlert sheet with native field-editor Undo enabled, because a synchronous
app-modal loop would disable SwiftUI command callbacks, Undo included. The sheet keeps normal native
text routing available without changing the repository rename operation. This follows [AppKit Undo ownership](https://developer.apple.com/library/archive/documentation/Cocoa/Conceptual/UndoArchitecture/Articles/AppKitUndo.html).


## Sequence navigation and motif search

`SequenceNavigation.swift` in SeqDeckCore owns transient `SequenceRegion` (start/count/length),
ordered `SequenceSelection` spans, stable extension anchors, IUPAC complement and exact
KMP motif matching. Navigation writes no feature JSON, SQL, stored DNA or topology.
A region can cross the origin only on explicitly circular records and never exceeds one
molecule. Feature selections retain pieces; copy reverses uniform reverse-feature traversal
into reference order. Unsupported/unresolved/order/mixed-strand locations cannot silently
produce partial or invented DNA. Cmd+C copies reference DNA; Shift-Cmd+C reverse-complements
the whole selected traversal. Single-feature copy omits gaps; feature-range extension includes them.

AppModel owns each record's selection, search results/current hit, query generation and
navigation token. Motif activation installs an ordinary coordinate selection. Manual selection
deactivates the hit without hiding the other results; an in-flight query is cancelled. Async
publication checks query generation, record ID and checksum. Close/restore discard tasks and
cached bytes; annotation changes refresh feature selection. These values are never serialized
into the ID-only workspace. Comparison keeps its own alignment-column model.

Exact DNA motif search accepts case-insensitive IUPAC letters and whitespace only; Find's other
inputs are described below. Symbols match literally,
both orientations are searched, palindromes are counted once, and overlaps are retained.
KMP scans each orientation in O(n+m), extending a circular scan by m-1 bases. Cached bytes,
a merged hit-coverage index and visible-row drawing avoid per-frame searching or scanning
all hits. GC prefix counts and cached map lane/path geometry avoid whole-sequence/feature
layout work during dragging. Selection navigation occurs on explicit tokens or view mounting,
not ordinary redraw. The Linear Map zooms in steps or to the selection until about 70 bases
fill its width; the Plasmid Map stays at overview scale.

The AppKit sequence canvas can draw an aligned complement row beside the feature and codon
tracks. Native responders own Copy and Reverse Complement within map focus;
text controls retain native copy and undo. Search dismissal returns focus to the map.
Annotation creation consumes a single contiguous region, including origin crossings, and
never substitutes a bounding span for a multipart feature. Restriction region filters consume
all selected spans using their top-cut inclusion semantics.


## Find, views and library interaction

### Find and selection

`PatternSearch` and `ProteinSearch` in SeqDeckCore extend exact motif search. Literal exact queries use KMP.

**IUPAC matching:**
- A query symbol matches every base it stands for.
- A *stored* ambiguous base matches only when all of its possibilities are allowed. This is the restriction-analysis rule, so a stored N never satisfies a specific query base.

**Approximate matching:**
- Substitution-only search allows up to three mismatches.
- Gapped search uses a 64-bit Myers bit-vector and reports the best end of each run of acceptable ends. A semi-global alignment over the short window then recovers the start, preferring the later start (shorter hit) on ties. Motifs over 64 bases are refused for gapped search rather than truncated.
- Palindromic queries are searched once and cover both strands.

**Hit model:** hits carry their edit count, a label (a CDS name or a frame such as “frame −2”), and, for a peptide crossing a join, its actual nucleotide pieces. Selection and highlighting use those pieces and never a bounding hull.

**Peptide search:**
- CDS hits come from DNA-derived translations, so stored /translation is not searched.
- Frame hits translate every frame, reading once around a circle plus enough bases to finish a peptide.
- A frame hit at the same DNA as a CDS hit is reported once.

**Within-selection scope** keeps only hits whose pieces lie entirely inside the captured ranges.

**Other Find inputs:**
- Queries that are not DNA are matched against feature names.
- Numbers jump to a base.
- A pasted FASTA header line is ignored.

Go To parses one-based inclusive positions. A start after the end wraps only on circular records.

Keyboard extension moves the free end of the selection while the anchor stays. It wraps on circles only while the selection is shorter than the molecule.

### Views, overlays and panels

Hidden features are presentation only:
- Hidden types are a preference.
- Individually hidden features are per tab and session.
- Hidden features remain in the feature table and inspector.

The nucleotide canvas lays out only visible features. Its fonts, strand and residue heights scale with zoom, and toggling the complement, translations or ruler changes the row geometry.

The split view shares one selection between the map and the sequence. `ViewportState` publishes the visible rows outside `AppModel`, so scrolling redraws only the map indicator. Map scroll targets are a 1×1 marker; an id placed after `.position` would make the target the whole canvas.

Composition overlays are display descriptors:
- The GC plot uses shared prefix sums and a centered window.
- Homopolymers (≥ 8) and exact direct or inverted repeats (≥ 16, seeded by 2-bit k-mers) are computed off the main thread when requested. Repeats are bounded to the 200 longest, and very frequent seeds are skipped.

The feature table computes rows per record version. Single-strand features report reference-order ends, so an origin-spanning join reads, for example, 5,501–100.

ORF analysis is detached and keyed by DNA checksum, topology and finder settings; its frame
indices are prepared before main-actor publication. Six-frame and selection translation lanes
retain at most 384 prepared lane rows (codons and attributed strings), invalidated by checksum,
wrapping, font, cell width, residue notation or appearance. Selection changes invalidate only
selection lanes. ORF labels are retained when the lane input changes rather than rebuilt during drawing.
Inspector protein analysis and feature-table filtering/sorting run in detached tasks, with
cancellation forwarded and stale results rejected; table selection reuses the displayed rows.
Bulk feature transforms also run off the main actor before the checked commit.
The editor's explicit translation refresh is prepared off the main actor before that commit.
Boundary hover retains the selected feature's pieces for up to four endpoint rows; row
rebuilds/reflows invalidate them, avoiding repeated scans through unrelated overlapping tracks.
History diff tasks forward cancellation and skip unchanged feature payloads. Read-only library
catalog/search statements opt into SQLite progress-handler cancellation; saved writes retain
their normal transaction completion semantics. A changed library query cancels its DNA scan
before the 120 ms text / 250 ms DNA debounce, and publication checks the captured query key.

### Library

Library drags carry record and folder UUIDs, never names. Drops use the same atomic, cycle-checked moves, and a drop on Trash still asks for confirmation.

File drops and Finder or Dock opens enter the import-review pipeline described below.
Selected readable items commit together. Folders are refused. Imports go to the visible
folder, to the Scratchpad while it is shown, or to the root for All Sequences, Favorites,
global search and Trash; queued batches retain the destination captured when they arrived.

The bundle registers DNA document types with the Alternate handler rank, so SeqDeck never claims to be their default application; it owns only its own `.seqdeck` bundle type.

Preview tabs are replaced only by the next preview. Explicit opens, annotation editing, digests and comparisons pin them.

Back/forward history and Quick Look are session only. Folder counts come from one grouped query on each refresh.

Show Digests is ⇧⌘E; macOS reserves ⌥⌘D for showing and hiding the Dock.

## Annotation, analysis and organization

### Committing annotation changes

`Repository.commitAnnotations(baseline:features:name:)` commits a whole edited feature list as one `annotation` version and one session undo step. The editor, bulk table actions, boundary resizes, "Annotate ORF" and "Annotate from Library" all use it.

Features keep their stored form unless they changed. Every changed or new feature passes `AnnotationForms.reconcile`, which:
- validates the type and label, that the location text equals the parsed expression and fits the DNA, the qualifier names, `codon_start`/`transl_table`, and `#RRGGBB` colors;
- for a changed CDS location, type, frame or code, moves the previous `/translation` into a note and re-derives it, and derives `/translation` for a new CDS;
- refuses those changes on translation-exception features;
- appends "; edited in SeqDeck" to the provenance.

Failures roll back both the database and the session history.

`LocationDraft` (in `FeatureDrafts.swift`) writes the location text of edited segments:
- All-reverse features become `complement(join(…))`. Mixed strands become `join(complement(a..b),c..d)` in traversal order.
- Partial markers follow the coordinate side, and circular origin crossings become explicit joins.
- An unedited location is never regenerated. This is consistent with [ADR 0001](adr/0001-feature-location-expressions.md): an edited local location is written canonically, and an untouched one keeps its spelling.

Colors are the ApE qualifiers `/ApEinfo_fwdcolor` and `/ApEinfo_revcolor`, and reverse-strand pieces use the latter. Per-type defaults are a display preference read through a cached table. That cache is cleared whenever defaults change, so drawing reads `UserDefaults` at most once after each change.

### Analysis

All analysis is display-only and nothing is stored.

- **ORFs:** `ORFFinder` scans each strand as a reading cycle. On a circle whose length is not a multiple of three, the three frames form one cycle of n codons. Scanning starts after a stop so every ORF is seen whole.
  - An ORF runs from the first start after a stop through the next stop, and never exceeds one circle. Starts are ATG for table 1, and ATG/GTG/TTG for table 11.
  - Results are computed off the main thread. They are cached per record by DNA checksum, topology, minimum length and code.
  - The sequence view packs ORF pieces into lanes per row and translates only the rows it draws.
- **Frame lanes:** these read each strand linearly, so codons that span a circular origin are not shown in frame lanes. They are shown in selection translations and ORFs.
- **Calculations:**
  - `ProteinProperties` and `MeltingTemperature` reproduce Biopython 1.85: ProtParam, and `Tm_NN` with DNA_NN3, `saltcorr=5` and self-complementarity detection. Unit tests pin the oracle values.
  - Protein values use only the DNA-derived translation. An X, from an unresolvable ambiguous codon, makes them unavailable, and the inspector names the codon.

### History

- `versionSummaries` lists versions without loading payloads, and `VersionDiff` compares two contents by feature identity.
- Snapshot display records carry the historical version ID, so they can never serve as an editing baseline.
- Restore appends a `restore` version through `restoreVersion` and clears that record's session annotation undo. The repository refuses it for Trash records and stale heads; Record History also refuses a version whose content equals the current one.

### Library

- **Queries:** `LibraryQuery` adds Include Subfolders (a recursive CTE), All Text, structured filters and an ID set (Favorites, bound as a JSON array) to the catalog query.
  - All Text also searches record definitions, notes and qualifier values. Qualifier values are read through `json_each`, with a raw-JSON prefilter only when the text needs no JSON escaping.
  - Modification dates come from the current version, and a migration baseline counts as the import time.
- **DNA search:** this reuses Find's matching rules (`PatternSearch`). Exact plain queries are prefiltered inside SQLite with `instr` on both strands and the circular junction. Scans are cancelled between records.
- **Annotate from My Library:**
  - The catalog holds complete, contiguous, single-strand features of at least 12 bp from other live records. It excludes `source`, partial, `order()`, between-base and unresolved features, and holds one record's DNA at a time.
  - Proposals come from a 12-mer index of the target and are verified exactly on both strands and across the origin. Identical features from several records are grouped. Features already present with the same type or label at the same location are skipped.
  - Proposals carry new UUIDs, the source qualifiers except `/translation`, and provenance naming the source record.
- **Library Undo:**
  - Library changes are `RecordPlacement`/`FolderPlacement` pairs. `applyPlacements` applies one atomically, but only if every record and folder still matches the expected placement.
  - Names change through `rename` versions; folders and Trash change in place.
  - The session journal competes with the active record's annotation history by recency. A refused step changes nothing and is dropped.
- **Favorites:** these are keyed by database path. Isolated, development and test runs use a separate defaults suite.

### Direct manipulation

Selection handles and boundary drags track the signed distance from the fixed end (`EndpointDrag`), so a circular selection keeps growing across the origin. Linear selections clamp at the ends.

Boundary drags apply only to locations recognized by `AnnotationForms.simpleLocation`, and never to translation-exception features. A drag that ends where it started commits nothing.



## Import review, export, images and backup care

### Import review and SnapGene

`ParsedImportFile` is shared by direct imports and `Repository.previewImport`.
The preview retains the source bytes and parsed records; committing it does not reread
files that might have changed. Read/parse failures remain visible and are excluded;
selected records from the readable files commit in one transaction. A single clean
file can import directly. Duplicate warnings match normalized DNA checksums against
live records, Trash and the rest of the batch, and say whether topology also matches.
They do not detect rotations or reverse complements. Skipping duplicates is an explicit choice.
Duplicate groups share immutable storage across preview items; complete match collections
remain available without allocating every pair. Exact-match skip decisions are indexed
by DNA checksum and topology. Each review row shows the full match count and at most
eight tooltip details, explicitly labeled when more matches exist.

`SnapGene` validates packet framing, the DNA cookie, IUPAC bases and feature XML.
It imports DNA, topology and representable local features, preserving strand and
traversal. The filename supplies the record name. Unsupported features and source
content produce import notes; primers, methylation and other packets remain in the
immutable source bytes. Invalid framing or DNA rejects the file. Rich qualifier
text is reduced to plain text; segment-color and directionality limitations are
reported. This is a bounded reader, not full SnapGene format parity.

`PendingImport` stores each batch and its destination. Presentation waits for model
and native sheets. Completing or cancelling a sheet drains the queue. Restore clears
pending imports and exchange sessions so they cannot publish into a replaced library. A full
restore therefore refuses to start while any window has a queued open, an import or bundle
preview or a review sheet, or while an accepted file drop is still loading its URLs (counted
on the `LibrarySession`), so a file opened or dropped from Finder is never silently dropped.
The receiving window counts its loading drops too: until their URLs reach its import queue,
it refuses to close and quitting reports unfinished work, so the URLs cannot arrive in a
closed window.

### Sequence and library export

`RegionExport` reads a contiguous selection (including an origin crossing) as a new,
linear molecule. It shifts retained feature coordinates and marks clipped ends partial.
CDS clipping adjusts `codon_start` and removes the old `/translation`. It refuses to
invent coordinates for unresolved locations, boundary between-base sites or positional
qualifiers it cannot rewrite; the UI lists exclusions before saving. An internal loss
within a CDS is excluded when the remaining pieces cannot retain one reading frame.
The source record and import bytes never change.

Bulk FASTA/GenBank uses current versions; Original Sources writes retained bytes.
`Repository.exportLibrary` holds one SQLite read snapshot while mirroring folders into
an empty destination. Names are sanitized and disambiguated by identity. Optional
Trash is separate. The JSON manifest records identities, versions, format problems
and byte checksums and is written last; `manifest.tsv` lists the same files without
the problem lists. A format that cannot faithfully
represent a record is reported while its other requested formats continue. I/O errors
and cancellation roll back files created by that run. Verification checks listed files
against the manifest; in the app it first requires `manifest.json` to equal the manifest
the export returned, so a rewritten manifest does not pass. It is not a repository
restore or a history-preserving bundle.
Cancellation is checked before each file's exclusive publication, including the final
JSON manifest. TSV fields reversibly escape backslash, tab, carriage return and newline
as `\\`, `\t`, `\r` and `\n`; JSON retains the original text. Verification rejects unknown
manifest formats/versions, escaping paths or symlinks, and contradictory descriptors
for a shared file before reading file contents. Agreeing shared files are read once.

### Images and comparison

Image export uses each view's renderer to produce PDF, then rasterizes PNG or converts
PDF paths/text to SVG. SVG omits gradients and raster effects such as band glow.
Sequence and comparison exports support visible content, selected rows/columns, and
whole content; long PDF exports break between rows/blocks. MSA selected columns are
exact, and visible crops retain complete cells and labels. Gel export uses the same
`GelFigure` as the live view, including up to three samples and two ladders. Rendering
uses captured inputs and rejects changed view generations; encoding is detached and
cancellable. Closing the source tab cancels its pending image export.

Comparison inputs may come from files, library snapshots or pasted text, without
adding repository records. `ComparisonSession` owns loaders, bounded comparison work,
translation work and MSA generation. `MultipleAlignment` merges independent pairwise
paths on the reference axis, left-aligning insertion groups and retaining separate
uncovered cells. It does not align queries to one another; the consensus row is a
per-column tally of query symbols, not an inferred consensus sequence.
Annotation changes rebind the existing DNA alignment and refresh derived protein rows;
restore/recovery cancels old sessions. See [comparison semantics](comparison.md).

### Backup care

Backup age uses timestamps in named deliberate snapshots, not file modification dates;
safety and migration snapshots do not satisfy the quit-backup interval. The per-library
setting defaults on and creates a backup on quit when the latest is over 24 hours old
or absent and the library contains any folder or record, including records in Scratchpad
or Trash. The repository checks its tables at quit even if a window is still refreshing
its sidebar. While an import, export or other exclusive work
is in progress, quitting shows an alert. Keep Working cancels the quit. Quit Anyway exits
without a quit backup: an uncommitted repository transaction is rolled back by SQLite, and an
unfinished export folder keeps its "incomplete" marker. A slow or failed quit backup can be skipped. There is no backup scheduler and no automatic retention or deletion.

`BackupVerifier` rejects the active database (including symbolic and hard links) and
journal/WAL-bearing inputs before copying bytes. It reads an accepted input once into
a private temporary copy and checks that copy with SQLite, restore validators and any
needed private schema upgrade. The source is never opened by SQLite. Validation does
not establish power-loss recovery or protect against losing the only disk copy.

## DNA editing, notes and exchange

### Schema v4

The migration runs through `Migrations.apply` behind the pre-migration backup gate:
- It rebuilds `record_versions` with the new kinds: `duplicate`, `bundle_import`, `notes`, `set_topology`, `set_origin`, `reverse_complement`, `dna_edit`, `paste` and `accept_changes`. Every row is copied and the copy verified before the old table is dropped, and the immutability triggers and indexes are recreated.
- It adds `record_notes`, `record_links` (`duplicate`, `bundle_import`, `backup_restore`), `version_operations` (a canonical, checksummed JSON operation record for each version that needs one: imports that declared a topology or came from pasted text or a saved scratch tab, duplicates, bundle imports, Set Topology, the DNA operations, and Undo and Redo of content, except annotation-only Undo and Redo versions written under schema 3, which may have none; migration, rename, annotation, restore and notes versions have no operation record and are described completely by their content and predecessor, and a restore version also names the version it restored in `origin_version_id`), Scratchpad membership, and a singleton library identity. The repository application ID is `SDKR`.
- New triggers keep original imports, operation records, links and the library identity immutable, and refuse inserts that would replace a stored identity.

Released v1 DDL is unchanged. The backup and restore validators accept v4 and upgrade v1–v3 private copies.

### DNA operations

`DNAEdit.swift`, `DNAEditPlan.swift`, `FeatureTransform.swift` and `FeaturePaste.swift` form a pure engine implementing the [DNA-edit decision](adr/0002-feature-coordinates-under-dna-edits.md):
- **Edit script:** an `EditScript` of `Replace`, `Rotate` and `ReverseComplement` steps.
- **Plan:** `plan(record:edits:options:)` gives per-feature outcomes: moved, grown, trimmed (partial), removed, blocked with a reason, translation superseded, merged at the origin. It also gives Extend choices.
- **Apply:** `apply()` produces the new content. An untouched location keeps its spelling; a transformed one is written canonically.

The app shows a review of the plan before every commit. `Repository.commitDNAOperation`, `commitPaste` and `commitAcceptedChanges` each append one version and store the operation record. ⌘Z appends `undo`/`redo` versions; history is never rewound.

**Engine-independent validation.** History validation runs on every open and restore. It replays the stored script to prove the DNA exactly (the format 1 script semantics are frozen) and checks feature identity bookkeeping: every predecessor feature is kept or recorded as removed, and new identities come only from paste copies. Validation checks the paste target against the script. When the source version is present, validation also compares the inserted text with the recorded source region in the selected orientation. When a copied history explicitly identifies an absent foreign source, only the target and replayed edit can be checked. Validation deliberately does not recompute features with the current engine: commits do that, so improving the engine can never make an existing library unreadable. Checksums detect accidental damage; they are not authentication.

**Exports after edits.** A record whose current DNA differs from its import exports GenBank with blank ACCESSION/VERSION and a "Derived from" entry in the SeqDeck comment (`GenBankIdentity`). If an exchanged copy lacks its original version, the exporter checks retained import bytes and suppresses the accession when the source DNA is ambiguous.

**App side.** Edit DNA is an in-memory draft (`DNADraftSession`): each run of keystrokes is one exact edit step with its own undo. Features follow approximately while typing, and the draft is re-planned off the main thread once typing pauses. Starting Review & Save freezes draft typing and Undo until the review ends. Every committed content operation calls `AppModel.noteContentOperation`, which:
- stamps ⌘Z recency against library and annotation actions;
- reloads the tab;
- refreshes state derived from the old DNA: restriction sites, ORFs, composition, Find hits, digests, gel lanes and image-export caches.

### Paste with features

Copy with Features puts plain DNA on the pasteboard plus a private reference (`com.chasekayrouz.seqdeck.copy-with-features`, JSON format 1): record ID, version ID and region. Paste uses the copied version even if its record changed since. Carried features get new identities, and the operation records the new-to-source feature map and the source checksum.

### Accept changes

`ChangeAggregation.swift` and `ChangeStaging.swift` turn pairwise or multiple-alignment comparisons into position-ordered proposals (`ChangeReview`, `StagedChangeSet`):
- Per-base events merge where every read agrees.
- Indels are trimmed and moved to their leftmost equivalent placement.
- Reads are classed as support, opposition, differing, ambiguous or not covering, judged over each change's equivalent window.
- Overlapping alternatives form conflicts that need an explicit choice.
- Ambiguous read bases, ambiguous placements, changes that cross (or could sit on either side of) a circular origin, and changes that no supporting read spans together with their flanking bases are ineligible.

Staging against the record moves indels within their window off feature edges; the DNA is identical. The stored provenance records reads, checksums, counts and the comparison method. Commit and history validation check that the staged evidence names the predecessor record and version. A DNA change marks a comparison stale, with a Re-run offer.

### Records, notes and the Scratchpad

- **Records and notes:** notes are part of version content (`notes` kind). When newer saved notes conflict with a local draft, the inspector keeps the typed text and blocks saving over the newer notes. Duplicate shares the source's import and links to the source version. Paste New Sequence stores the exact pasted text as its import.
- **Topology:** topology may be declared per FASTA row at import; FASTA alone never establishes it.
- **Scratchpad:** Scratchpad records are real versioned records, hidden from default library queries. Any move into the library ends their membership, and Discard moves them to Trash through the library journal.
- **Scratch tabs:** File ▸ Open Without Importing… and Option-file-drop share the import parser for FASTA, GenBank and SnapGene. Each file is parsed off the main actor and opens one in-memory `scratch:` tab per record in source order. Tabs from one file share an immutable source snapshot with its filename, original bytes and parsed records. Each tab exposes its input header, source position and parser warnings. Unmodeled headers and SnapGene content remain in the original bytes. A file that fails to parse opens no tabs.
- **Scratch edits and promotion:** The normal annotation editor validates and reconciles individual creates and edits against a scratch revision. Single-feature deletion uses the same reconciliation. Undo and Redo use tab-local snapshots. File DNA and source topology are retained. FASTA and plain DNA take explicit topology before annotations are added. Pasted input can be replaced when its annotations match the parsed input. Saved-record content operations require a library record. Scratch tabs are session-only and use the existing close and quit prompts. Promotion inserts the original input and parsed annotation baseline, then an annotation version if the final features differ. Siblings share one import row even when saved separately. Group promotion and its library Undo are both atomic. No promotion rereads or writes the selected source path.

### Bundles and selective restore

- **`.seqdeck` bundles:** standalone SQLite files (application ID `SDKB`, bundle formats 1 and 2) using the repository's table names, so full histories are checked by the same history validator.
- **Contents:** head-only bundles carry no operation records. Original import bytes are always included. A paste whose source is outside the bundle is explicitly marked foreign; its DNA is still proven by replay.
- **Folder exchange.** Format 2 writes source folder UUIDs, parent UUIDs and record placements. Selected-record bundles carry the ancestors of those records. Sidebar folder exports carry the selected folder as their root and all descendants, including empty and Trash-only folders, plus live records in those folders. The export rechecks the reviewed folder tree and record membership in the read snapshot used to write the bundle.
- **Import.** Preview validates a frozen, read-only snapshot. Import rechecks the file checksum and gives records, versions, features and imports new UUIDs, remaps internal references, and adds a `bundle_import` link. Optional path recreation gives each needed folder a fresh UUID beneath the chosen destination in the same transaction. Full selection includes all bundled folders. Partial selection includes only checked records’ ancestors. Format 1 folder labels are display-only, and Scratchpad imports are flat. Undo sends copied records to Trash and leaves recreated folders in place.
- **Selective restore:** checks a standalone backup, freezes it through SQLite and validates the private copy, then copies chosen records into the current library as new linked records (`backup_restore`). The library is never replaced.


Bundle import and selective restore require a standalone SQLite file in DELETE journal mode. While freezing the source, SeqDeck holds a read transaction and checks the file checksum against the preview.
