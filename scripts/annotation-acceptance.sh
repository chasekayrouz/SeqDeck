#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/swift.sh build
seqdeck_bin="$(./scripts/swift.sh build --show-bin-path)"
seqdeck_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/SeqDeckAnnotations.XXXXXX")"
seqdeck_output="$PWD/dist/annotation-validation"
python3 -c 'import subprocess,sys; subprocess.run(sys.argv[1:],check=True,timeout=120)' "$seqdeck_bin/SeqDeck" --smoke-test "$seqdeck_test_dir" --annotation-acceptance "$seqdeck_output"
cat "$seqdeck_output/result.txt"
grep -q '^PASS:' "$seqdeck_output/result.txt"
printf 'Isolated annotation library: %s\n' "$seqdeck_test_dir"
