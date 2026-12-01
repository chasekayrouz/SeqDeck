#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
seqdeck_sample="${1:-$PWD/Fixtures/Comparison/expected.gb}"
seqdeck_output="${2:-$PWD/dist/visual-validation}"
./scripts/swift.sh build
seqdeck_bin="$(./scripts/swift.sh build --show-bin-path)"
seqdeck_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/SeqDeckVisual.XXXXXX")"
python3 -c 'import subprocess,sys; subprocess.run(sys.argv[1:],check=True,timeout=120)' "$seqdeck_bin/SeqDeck" --smoke-test "$seqdeck_test_dir" --visual-acceptance "$seqdeck_sample" "$seqdeck_output"
cat "$seqdeck_output/result.txt"
grep -q '^PASS:' "$seqdeck_output/result.txt"
python3 -c 'import subprocess,sys; subprocess.run(sys.argv[1:],check=True,timeout=30)' "$seqdeck_bin/SeqDeck" --smoke-test "$seqdeck_test_dir" --visual-acceptance "$seqdeck_sample" "$seqdeck_output" --verify-appearance
cat "$seqdeck_output/appearance-result.txt"
grep -q '^PASS:' "$seqdeck_output/appearance-result.txt"
printf 'Isolated visual library: %s\n' "$seqdeck_test_dir"
