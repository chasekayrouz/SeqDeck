#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/swift.sh build
seqdeck_bin="$(./scripts/swift.sh build --show-bin-path)"
seqdeck_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/SeqDeckPhase3.XXXXXX")"
seqdeck_parent="${1:-$PWD/dist/phase3-validation}"
# Both launches use the same isolated preferences home for AppStorage and native window state.
mkdir -p "$seqdeck_test_dir/PreferencesHome" "$seqdeck_parent"
seqdeck_output="$(mktemp -d "$seqdeck_parent/run.XXXXXX")"
export CFFIXED_USER_HOME="$seqdeck_test_dir/PreferencesHome"
printf 'Evidence: %s\n' "$seqdeck_output"
python3 -c 'import subprocess,sys; subprocess.run(sys.argv[1:],check=True,timeout=420)' "$seqdeck_bin/SeqDeck" --smoke-test "$seqdeck_test_dir" --phase3-acceptance "$seqdeck_output"
cat "$seqdeck_output/result.txt"
grep -q '^PASS:' "$seqdeck_output/result.txt"
python3 -c 'import subprocess,sys; subprocess.run(sys.argv[1:],check=True,timeout=60)' "$seqdeck_bin/SeqDeck" --smoke-test "$seqdeck_test_dir" --phase3-acceptance "$seqdeck_output" --verify-favorites
cat "$seqdeck_output/relaunch-result.txt"
grep -q '^PASS:' "$seqdeck_output/relaunch-result.txt"
printf 'Isolated Phase 3 library: %s\n' "$seqdeck_test_dir"
