#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/swift.sh build
seqdeck_bin="$(./scripts/swift.sh build --show-bin-path)"
seqdeck_temp="$(mktemp -d "${TMPDIR:-/tmp}/SeqDeckStartup.XXXXXX")"
seqdeck_output="${1:-$PWD/dist/phase5-startup-validation}"
mkdir -p "$seqdeck_output"
seqdeck_run="$(mktemp -d "$seqdeck_output/run.XXXXXX")"
printf 'Isolated startup fixtures: %s\nEvidence: %s\n' "$seqdeck_temp" "$seqdeck_run"
python3 - "$seqdeck_bin/SeqDeck" "$seqdeck_temp" "$seqdeck_run" <<'PYRUN'
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path
import codecs
import json
import os
import sqlite3
import subprocess
import sys
import time
import uuid

exe, temporary, output = sys.argv[1:]
temporary, output = Path(temporary), Path(output)
fixture = Path("Fixtures/released-v3.sql").read_text()
record_id = "61385ABE-D331-44F3-B658-7229F3638750"
version_id = "F06BECCA-360C-447E-8BB0-34ACF93B9E7B"
reference_id = "22222222-2222-4222-8222-222222222222"
expected = dict(version=2, windows=[
    dict(version=1, location="root", tabIDs=[reference_id, record_id], activeID=reference_id, inspectorVisible=False),
    dict(version=1, location="33333333-3333-4333-8333-333333333333", tabIDs=[record_id], activeID=record_id, inspectorVisible=True),
])
scaled_count = 25_000

def released(path, count):
    with closing(sqlite3.connect(path)) as connection:
        connection.create_function("unistr", 1, lambda value: codecs.decode(value, "unicode_escape"))
        connection.executescript(fixture)
        connection.execute("PRAGMA foreign_keys=ON")
        record = connection.execute("SELECT * FROM records WHERE id=?", (record_id,)).fetchone()
        version = connection.execute("SELECT * FROM record_versions WHERE id=?", (version_id,)).fetchone()
        records, versions, heads = [], [], []
        for _ in range(count):
            row_id, head_id = str(uuid.uuid4()).upper(), str(uuid.uuid4()).upper()
            records.append((row_id, *record[1:]))
            versions.append((head_id, row_id, *version[2:]))
            heads.append((row_id, head_id))
        with connection:
            connection.executemany("INSERT INTO records VALUES (?,?,?,?,?,?,?,?,?,?,?)", records)
            connection.executemany("INSERT INTO record_versions VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", versions)
            connection.executemany("INSERT INTO record_heads VALUES (?,?)", heads)

def make_case(name, database=None):
    root = temporary / name
    artifacts = output / name
    artifacts.mkdir()
    (artifacts / "Expected-Workspace.json").write_text(json.dumps(expected))
    if database is None:
        root.mkdir()
        (root / "PreferencesHome").mkdir()
        database = root / "repository.sqlite"
        (root / "repository.workspace.json").write_text(json.dumps(expected))
    return artifacts, database

def run(mode, artifacts, database):
    env = dict(os.environ, CFFIXED_USER_HOME=str(database.parent / "PreferencesHome"), SEQDECK_DATABASE_PATH=str(database))
    try:
        process = subprocess.run([exe, "--phase5-startup", mode, str(artifacts)], env=env, timeout=150)
    except subprocess.TimeoutExpired:
        raise SystemExit(f"{mode}: timed out. See {artifacts / 'progress.txt'}") from None
    result = artifacts / "result.txt"
    text = result.read_text() if result.exists() else ""
    print(text, end="", flush=True)
    if process.returncode or not text.startswith("PASS:"):
        raise SystemExit(f"{mode}: failed. See {artifacts}")

def verify_quit(database, baseline, artifacts):
    backups = sorted((database.parent / "Backups").glob("SeqDeck-*.sqlite"))
    gate = [p for p in backups if "pre-migration-v3" in p.name]
    quit = [p for p in backups if p.name.startswith("SeqDeck-backup-")]
    assert len(gate) == len(quit) == 1 and len(backups) == 2, backups
    projected_tables = ["records", "imports", "features", "record_metadata", "folders", "record_heads", "record_versions", "version_features"]
    with closing(sqlite3.connect(baseline)) as source:
        for path, expected_schema in [(gate[0], 3), (quit[0], 4), (database, 4)]:
            if path != database:
                assert not Path(str(path) + "-wal").exists(), path
                assert not Path(str(path) + "-journal").exists(), path
            with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as db:
                assert db.execute("PRAGMA integrity_check").fetchall() == [("ok",)], path
                assert db.execute("PRAGMA foreign_key_check").fetchall() == [], path
                assert db.execute("PRAGMA user_version").fetchone() == (expected_schema,), path
                assert db.execute("PRAGMA application_id").fetchone() == (0 if expected_schema == 3 else 0x53444B52,), path
                assert db.execute("SELECT count(*) FROM records").fetchone() == (scaled_count + 3,), path
                db.execute("ATTACH DATABASE ? AS original", (str(baseline),))
                for table in projected_tables:
                    fields = ", ".join('"' + row[1] + '"' for row in source.execute(f"PRAGMA table_info({table})"))
                    old = f"SELECT {fields} FROM original.{table}"
                    new = f"SELECT {fields} FROM main.{table}"
                    assert db.execute(old + " EXCEPT " + new + " LIMIT 1").fetchone() is None, (path, table)
                    assert db.execute(new + " EXCEPT " + old + " LIMIT 1").fetchone() is None, (path, table)
    (artifacts / "Backup-Verification.txt").write_text(
        f"PASS: native deferred quit preserved all v3 rows and original BLOBs in a standalone v3 gate backup, "
        f"a standalone validated v4 quit backup and the migrated repository.\n{gate[0]}\n{quit[0]}\n")

opening, opening_db = make_case("opening")
released(opening_db, scaled_count)
(opening / "Finder-Startup.fasta").write_bytes(b">Finder Startup\r\nTTTGCCATCTA\r\n")
quit_artifacts, quit_db = make_case("quit")
# Duplicate the closed, disposable baseline through SQLite's backup API.
baseline = temporary / "baseline.sqlite"
with closing(sqlite3.connect(opening_db)) as source:
    for destination in (baseline, quit_db):
        with closing(sqlite3.connect(destination)) as target:
            source.backup(target)
def protected_files(path):
    # Read in a child process: closing any descriptor to a file drops this process's own POSIX
    # locks on it, and this process may be the SQLite holder whose lock the busy case relies on.
    reader = ("import hashlib, json, sys; from pathlib import Path; d = Path(sys.argv[1]); "
              "print(json.dumps({p.name: hashlib.sha256(p.read_bytes()).hexdigest() "
              "for p in sorted(d.iterdir()) if p.is_file() and p.name != sys.argv[2]}))")
    return json.loads(subprocess.check_output([sys.executable, "-c", reader, str(path.parent), path.with_suffix(".lock").name]))

busy, busy_db = make_case("busy")
released(busy_db, 0)
with ThreadPoolExecutor(max_workers=1) as runner:
    with closing(sqlite3.connect(busy_db)) as holder:
        assert holder.execute("PRAGMA journal_mode=WAL").fetchone() == ("wal",)
        holder.execute("SELECT count(*) FROM records").fetchone()
        held_bytes = protected_files(busy_db)
        result = runner.submit(run, "busy", busy, busy_db)
        while not (busy / "in-use-shown").exists():
            if result.done():
                result.result()
                raise SystemExit("Busy case ended before it showed the in-use screen")
            time.sleep(0.05)
        assert protected_files(busy_db) == held_bytes, "busy refusal changed library files"
    # SQLite itself can checkpoint or remove sidecars when the holder closes.
    released_bytes = protected_files(busy_db)
    (busy / "holder-closed").touch()
    result.result()
assert protected_files(busy_db) == released_bytes, "retry or quit changed library files"
assert not (busy_db.parent / "Backups").exists()

decline, decline_db = make_case("decline")
released(decline_db, 0)
unchanged = protected_files(decline_db)
run("decline", decline, decline_db)
assert protected_files(decline_db) == unchanged
assert not (decline_db.parent / "Backups").exists()
run("opening", opening, opening_db)
run("quit", quit_artifacts, quit_db)
verify_quit(quit_db, baseline, quit_artifacts)
reopen, _ = make_case("reopen", quit_db)
run("reopen", reopen, quit_db)
recovery, recovery_db = make_case("recovery")
damaged = b"deliberately damaged isolated startup acceptance library\n"
recovery_db.write_bytes(damaged)
candidate = recovery / "Candidate.sqlite"
released(candidate, 0)
candidate_bytes = candidate.read_bytes()
(recovery / "Finder-Recovery.fasta").write_bytes(b">Finder Recovery\r\nGGATACACCTT\r\n")
run("recovery", recovery, recovery_db)
evidence = list((recovery_db.parent / "Backups").glob("SeqDeck-damaged-*/repository.sqlite"))
assert len(evidence) == 1 and evidence[0].read_bytes() == damaged, evidence
assert candidate.read_bytes() == candidate_bytes
print("PASS: Recovery preserves the malformed library and untouched candidate bytes.")
PYRUN
