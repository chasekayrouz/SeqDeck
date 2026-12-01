#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/swift.sh build
seqdeck_bin="$(./scripts/swift.sh build --show-bin-path)"
seqdeck_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/SeqDeckPhase5.XXXXXX")"
mkdir -p "$seqdeck_test_dir/PreferencesHome" "$seqdeck_test_dir/Library"
seqdeck_parent="${1:-$PWD/dist/phase5-validation}"
mkdir -p "$seqdeck_parent"
seqdeck_output="$(mktemp -d "$seqdeck_parent/run.XXXXXX")"
export CFFIXED_USER_HOME="$seqdeck_test_dir/PreferencesHome"
export SEQDECK_DATABASE_PATH="$seqdeck_test_dir/Library/repository.sqlite"
printf 'Isolated Phase 5 library: %s\nEvidence: %s\n' "$SEQDECK_DATABASE_PATH" "$seqdeck_output"
python3 - "$seqdeck_bin/SeqDeck" "$seqdeck_output" <<'PYRUN'
from pathlib import Path
import os
import subprocess
import sys

exe, output = sys.argv[1:]
command = [exe, "--phase5-acceptance", output]
bundles_only = os.environ.get("SEQDECK_PHASE5_BUNDLES_ONLY") == "1"
if bundles_only:
    command.append("--phase5-bundles-only")
elif os.environ.get("SEQDECK_PHASE5_DELTA_ONLY") == "1":
    command.append("--phase5-delta-only")
elif os.environ.get("SEQDECK_PHASE5_WINDOWS_ONLY") == "1":
    command.append("--phase5-windows-only")
for relaunch in ((False,) if bundles_only else (False, True)):
    result = Path(output) / ("Relaunch" if relaunch else "") / "result.txt"
    try:
        run = subprocess.run(command + (["--verify-phase5-relaunch"] if relaunch else []),
                             timeout=360)
    except subprocess.TimeoutExpired:
        raise SystemExit(f"Phase 5 timed out. See {result.parent / 'progress.txt'}") from None
    report = result.read_text() if result.exists() else ""
    print(report, end="")
    if run.returncode or not report.startswith("PASS:"):
        raise SystemExit(f"Phase 5 acceptance failed. See {result.parent}")
PYRUN
