#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/swift.sh build
seqdeck_bin="$(./scripts/swift.sh build --show-bin-path)"
seqdeck_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/SeqDeckPublicAcceptance.XXXXXX")"
python3 -c 'import subprocess, sys; subprocess.run(sys.argv[1:], check=True, timeout=90)' "$seqdeck_bin/SeqDeck" --smoke-test "$seqdeck_test_dir" --public-corpus "$PWD/Fixtures/PublicGenBank"
cat "$seqdeck_test_dir/public-result.txt"
grep -q '^PASS:' "$seqdeck_test_dir/public-result.txt"
python3 -c 'import subprocess, sys; subprocess.run(sys.argv[1:], check=True, timeout=90)' "$seqdeck_bin/SeqDeck" --smoke-test "$seqdeck_test_dir" --public-corpus "$PWD/Fixtures/PublicGenBank" --verify-public-corpus
cat "$seqdeck_test_dir/public-relaunch-result.txt"
grep -q '^PASS:' "$seqdeck_test_dir/public-relaunch-result.txt"
printf 'Isolated public-corpus repository: %s\n' "$seqdeck_test_dir"
