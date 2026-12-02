# Guard who has a library open, and upgrade a library only with consent

**Status:** Accepted — 2026-12-01, for SeqDeck 0.8.0.

## Context

A SeqDeck library is one SQLite database in a folder. Two running copies of SeqDeck can
reach the same library: the downloaded app and a copy built from source and named
`SeqDeck.app` share one identity and one library, and one app can be started twice. Before
0.8.0 nothing stopped this. SQLite serializes the copies' writes, but the copies did not
otherwise coordinate.

Library upgrades are one-way. Versions made for an older library format refuse an
upgraded library. Before 0.8.0 a newer version upgraded the library at launch
without asking. An older copy that was still running could then write to the upgraded
library and leave it unopenable, and those writes were missing from the pre-migration
backup.

Versions before 0.8.0 also treat every failed open, including one that fails only because
another program holds the database, as damage: they offer Recovery Mode, and its restore
moves the library files aside without checking whether another program uses them.

Binding constraints, from SeqDeck's data-integrity rules:
- Never reset, silently change or overwrite a library.
- Every upgrade goes through the pre-migration backup gate.
- A refusal leaves the library's files as they were.

## Decision summary

1. **Two guards with different lifetimes.** A *library lock file* is held for the life of
   the process. *SQLite exclusivity* is held only while an existing library is checked at
   open and, with consent, upgraded.
2. **Consent bound to the exact starting format.** An existing library at an older format
   is upgraded only after the user approves that format on a prompt in the app. Nothing
   else approves.
3. **Refuse a busy library.** When another copy holds the library lock file, the new
   launch identifies the holder if possible and offers only Quit. When the SQLite check
   finds the database busy, SeqDeck offers Try Again and Quit. Both refusals preserve the
   library. Recovery Mode also checks for another program's locks before moving files.

## The library lock file

Before any window exists, each launch opens a lock file beside the database, named after
it with `.lock` in place of its extension (`repository.lock`). When the database path is a
symbolic link, it also opens one beside the file the link leads to. The file is opened
with an exclusive, non-blocking `flock` taken as part of the open, so two launches cannot
both succeed. The launch writes `SeqDeck <process ID> <version>` into it and keeps it open
until the process exits, also in Recovery Mode. The kernel releases the lock when the
process ends, including after a crash. Before opening, retrying, upgrading or recovering,
SeqDeck checks the resolved database path and the device and inode of the existing database
and its lock files. When recovery installs its validated snapshot, subsequent checks expect
that snapshot at the requested path.

- A second launch of 0.8.0 or later finds the lock taken. It shows "This library is
  already open." with the holder's version and process ID when it can read them, and
  quits without opening the library.
- The file is never deleted. A new file at the same name would be a different file with
  its own lock, so a copy that deleted and recreated it could run beside the copy still
  holding the old one.
- The text inside is diagnostic only. The kernel's lock, not the text, decides.
- An empty file is accepted. A record is one line of at most 256 bytes, including its final
  newline, with single spaces between `SeqDeck`, a positive 32-bit signed decimal process ID without
  leading zeros, and the version. The version is `development build` or a nonempty token of
  ASCII letters, digits, dots, hyphens, underscores and plus signs. SeqDeck writes
  `development build` when the build’s version cannot fit this format.
- A lock file that is not a regular file with one link, or holds something other than
  SeqDeck's text, is refused. So is a library file whose own name ends in `.lock`.
- A volume that cannot lock the file refuses the launch: SeqDeck does not run a library
  unguarded.

The lock stops only copies that take it, that is SeqDeck 0.8.0 and later.

## SQLite exclusivity at open and during an upgrade

At each open of an existing library, SeqDeck checks for conflicting SQLite locks at that
moment. This covers programs that ignore the lock file, including
SeqDeck versions before 0.8.0 that are already running. SeqDeck opens one read-write
connection in SQLite's exclusive locking mode and begins and rolls back an exclusive
transaction. That succeeds only when no other connection holds a SQLite lock on the
database. A connection in WAL mode that has read the database keeps such a lock while it
stays open, so an idle reader is found as well. The connection does not checkpoint when it
closes, and in WAL mode it keeps its index in its own memory, so declining an upgrade
leaves a WAL file as it was.

On that same connection SeqDeck reads the format, checks consent, saves the pre-migration
backup and runs the upgrade while SQLite excludes other readers and writers. Then the
connection closes and the session connection opens. Before reading anything, the session
connection confirms that the path still names the same file (device and inode). It then
confirms the current format and validates the whole library on that connection. If the file was
replaced or its format changed, SeqDeck shows "Check this library again." and opens
nothing.

When this check finds the library busy, SeqDeck shows "Another program is using this
library." with Try Again and Quit. After any other failed open, it asks the kernel whether
another process holds SQLite's lock bytes on the library files before it shows Recovery
Mode, and shows the in-use screen instead if one does. Recovery Mode repeats that check
before it starts and immediately before it moves files. If it cannot show that the files
it moved are idle, or a rollback finds them in use, it keeps its recovery folder and names
it. If another file has taken the installed snapshot’s place, rollback leaves that file and
its sidecars in place and reports the recovery folder containing the originals.

### Why exclusivity is not held for the whole session

Holding SQLite exclusivity while SeqDeck runs would make every later open by another
program fail. Versions before 0.8.0 answer a failed open with Recovery Mode, whose restore
moves the library files without checking for other users, so a busy library would invite
that restore over a library in use. With an ordinary shared session, an older copy of the
same format that is started later opens the library normally, and SQLite serializes the
two copies' writes. The lock file already stops later copies of 0.8.0 and later for the
whole session. Exclusivity is needed only where a second writer would do damage that
SQLite cannot prevent: while SeqDeck decides whether to upgrade, and while it upgrades.

## Consent to upgrade

An existing library whose format is older than this version's is opened only with an
approval for exactly its format. Without one, SeqDeck stops before writing anything and
asks: "Upgrade this library for SeqDeck *version*?", naming the library's format and the
new one, saying that it saves a complete backup first and that versions made for an
older library format can’t open the upgraded library, and asking the user to quit every other copy of SeqDeck first.

- **Upgrade Library** passes an approval for the format shown. If the library's format is
  no longer the one shown when the approval arrives, the approval doesn't apply: SeqDeck
  asks again for the format it now finds, or reports that the library changed. A delayed
  press from an old window or from Try Again cannot approve a different decision.
- **Quit** or ⌘Q quits SeqDeck without upgrading or making a backup. The next launch
  asks again.
- Restore, Recovery Mode's restore, Verify Backup and Restore Records upgrade only private
  copies of a backup and never ask. The backup file itself is never changed.

### Why approval never comes from an argument, environment variable or default

An upgrade is one-way, so the approval must come from a person who has seen which formats
are involved and the warning about older versions, at the moment it applies. A launch
argument, an environment variable or a stored preference is set before that, can outlive
the moment it was meant for, and can be passed on to later launches or other tools without
anyone seeing the prompt. Opening a library therefore refuses an upgrade unless it is
given an approval, and the only source of one for a live library is the button on the
prompt. Automated startup checks press that same button.

## Consequences

- The app gains three startup screens besides Recovery Mode: the upgrade prompt,
  "Another program is using this library." and "Check this library again.". Each has Quit
  and one action.
- The library folder holds a permanent `repository.lock`. The check that keeps the
  development app and the released app apart also follows the lock file, including where a
  linked database's lock file lies.
- Declining the prompt or finding the library busy before migration starts creates no
  pre-migration backup. Once saved, that backup remains even if migration or the next
  open fails.
- Both guards are tested on temporary libraries with separate processes that hold locks,
  including a lock holder that is killed. A startup acceptance script drives the upgrade
  prompt and the in-use screen through their real buttons and ⌘Q and compares the
  library's files before and after.

## Limits

- Versions before 0.8.0 ignore the lock file.
- An older copy started while a newer one upgrades the library is not stopped, and neither
  is an older copy of the same library format started after a new copy.
- A program that has opened the database file but holds no SQLite lock on it passes the
  check; in rollback mode an idle connection holds none.
- Hard-linked database files, a replaced or deleted lock file and network volumes are
  outside what the lock protects.
- Recovery's final lock check is a point-in-time check: a program can open the files just
  after it.
- Tests of these guards used local volumes and did not run an older SeqDeck app alongside 0.8.0.
