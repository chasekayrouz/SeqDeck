#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/swift.sh build
seqdeck_bin="$(./scripts/swift.sh build --show-bin-path)"
seqdeck_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/SeqDeckSidebar.XXXXXX")"
# Each run writes into a new folder, so nothing already in the output folder is touched.
seqdeck_parent="${1:-$PWD/dist/sidebar-validation}"
mkdir -p "$seqdeck_parent"
seqdeck_output="$(mktemp -d "$seqdeck_parent/run.XXXXXX")"
python3 -c 'import subprocess,sys; subprocess.run(sys.argv[1:],check=True,timeout=120)' "$seqdeck_bin/SeqDeck" --smoke-test "$seqdeck_test_dir" --sidebar-acceptance "$seqdeck_output"
cat "$seqdeck_output/result.txt"
grep -q '^PASS:' "$seqdeck_output/result.txt"
printf 'Isolated sidebar library: %s\n' "$seqdeck_test_dir"
printf 'Evidence: %s\n' "$seqdeck_output"
