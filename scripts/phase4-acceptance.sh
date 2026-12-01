#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/swift.sh build
seqdeck_bin="$(./scripts/swift.sh build --show-bin-path)"
seqdeck_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/SeqDeckPhase4.XXXXXX")"
seqdeck_parent="${1:-$PWD/dist/phase4-validation}"
# AppStorage and native window state must also stay outside the daily defaults.
mkdir -p "$seqdeck_test_dir/PreferencesHome" "$seqdeck_test_dir/Library" "$seqdeck_parent"
seqdeck_output="$(mktemp -d "$seqdeck_parent/run.XXXXXX")"
export CFFIXED_USER_HOME="$seqdeck_test_dir/PreferencesHome"
printf 'Evidence: %s\n' "$seqdeck_output"
python3 -c 'import subprocess,sys; subprocess.run(sys.argv[1:],check=True,timeout=900)' "$seqdeck_bin/SeqDeck" --smoke-test "$seqdeck_test_dir/Library" --phase4-acceptance "$seqdeck_output"
cat "$seqdeck_output/result.txt"
grep -q '^PASS:' "$seqdeck_output/result.txt"
printf 'Isolated Phase 4 library: %s\n' "$seqdeck_test_dir/Library"
# The actual quit backup, on a second disposable library addressed by SEQDECK_DATABASE_PATH
# (not --smoke-test, which bypasses it). Each process exits before the next starts.
python3 - "$seqdeck_bin/SeqDeck" "$seqdeck_test_dir" "$seqdeck_output" <<'PYQUIT'
from pathlib import Path
import os, sqlite3, subprocess, sys
exe, temporary, output = sys.argv[1:]
library = Path(temporary) / 'QuitLibrary'
library.mkdir()
environment = dict(os.environ, SEQDECK_DATABASE_PATH=str(library / 'repository.sqlite'))
snapshots = []
for existing in (False, True):
    evidence = Path(output) / ('Quit-Existing' if existing else 'Quit-New')
    evidence.mkdir(exist_ok=True)
    command = [exe, '--phase4-quit-acceptance', str(evidence)]
    if existing:
        command.append('--existing-backup')
    subprocess.run(command, env=environment, check=True, timeout=90)
    assert (evidence / 'result.txt').read_text().startswith('READY:'), (evidence / 'result.txt').read_text()
    found = sorted((library / 'Backups').glob('SeqDeck-backup-*.sqlite'))
    assert len(found) == 1, found
    assert all(p.resolve().parent == (library / 'Backups').resolve() for p in (library / 'Backups').iterdir()), 'Only this library\'s Backups folder is written'
    if existing:
        assert found == snapshots, 'A recent backup must not create another snapshot'
    snapshots = found
    with sqlite3.connect(found[0].as_uri() + '?mode=ro&immutable=1', uri=True) as connection:
        assert connection.execute('PRAGMA integrity_check').fetchone() == ('ok',)
        assert connection.execute('SELECT name,bases FROM records').fetchall() == [('Quit acceptance', 'ACGTTGCAACGTTGCA')]
    assert not Path(str(found[0]) + '-wal').exists()
    assert not Path(str(found[0]) + '-journal').exists()
result = 'PASS: a native Command-Q created one valid backup in the isolated library\'s Backups folder; a second quit reused the recent backup.\nLibrary: ' + str(library) + '\n'
(Path(output) / 'quit-result.txt').write_text(result)
print(result, end='')
PYQUIT
