#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/swift.sh build
seqdeck_bin="$(./scripts/swift.sh build --show-bin-path)"
seqdeck_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/SeqDeckSmoke.XXXXXX")"
python3 -c 'import subprocess, sys; subprocess.run(sys.argv[1:], check=True, timeout=60)' "$seqdeck_bin/SeqDeck" --smoke-test "$seqdeck_test_dir"
cat "$seqdeck_test_dir/result.txt"
grep -q '^PASS:' "$seqdeck_test_dir/result.txt"
python3 -c 'import subprocess, sys; subprocess.run(sys.argv[1:], check=True, timeout=60)' "$seqdeck_bin/SeqDeck" --smoke-test "$seqdeck_test_dir" --verify-workspace
cat "$seqdeck_test_dir/relaunch-result.txt"
grep -q '^PASS:' "$seqdeck_test_dir/relaunch-result.txt"
python3 -c 'from pathlib import Path; import sys; p=Path(sys.argv[1]); [q.unlink(missing_ok=True) for q in (Path(str(p)+"-wal"), Path(str(p)+"-shm"))]; p.write_bytes(b"corrupt active repository for isolated recovery smoke test")' "$seqdeck_test_dir/repository.sqlite"
python3 -c 'import subprocess, sys; subprocess.run(sys.argv[1:], check=True, timeout=60)' "$seqdeck_bin/SeqDeck" --smoke-test "$seqdeck_test_dir" --verify-recovery
cat "$seqdeck_test_dir/recovery-result.txt"
grep -q '^PASS:' "$seqdeck_test_dir/recovery-result.txt"
python3 -c 'from pathlib import Path; import sys; p=Path(sys.argv[1]); [q.unlink(missing_ok=True) for q in (p, Path(str(p)+"-wal"), Path(str(p)+"-shm"))]' "$seqdeck_test_dir/repository.sqlite"
python3 -c 'import subprocess, sys; subprocess.run(sys.argv[1:], check=True, timeout=60)' "$seqdeck_bin/SeqDeck" --smoke-test "$seqdeck_test_dir" --verify-missing
cat "$seqdeck_test_dir/missing-result.txt"
grep -q '^PASS:' "$seqdeck_test_dir/missing-result.txt"
printf 'Isolated database and window render: %s\n' "$seqdeck_test_dir"
