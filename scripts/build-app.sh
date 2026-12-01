#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# VERSION requires one version=major.minor.patch line and one build=<positive integer> line.
# Numbers are decimal with no leading zeros.
seqdeck_version_fields="$(/usr/bin/python3 -I - <<'PY'
import re
from pathlib import Path

formats = {b"version": rb"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}", b"build": rb"[1-9][0-9]*"}
fields = {}
try:
    lines = Path("VERSION").read_bytes().splitlines()
except OSError:
    raise SystemExit("Missing or unreadable VERSION file") from None
for line in lines:
    key, sep, value = line.partition(b"=")
    if not sep or key not in formats or not re.fullmatch(formats[key], value):
        raise SystemExit("Malformed VERSION field")
    if key in fields:
        raise SystemExit("Duplicate VERSION field")
    fields[key] = value.decode("ascii")
if fields.keys() != {b"version", b"build"}:
    raise SystemExit("VERSION needs exactly one version and one build")
print(fields[b"version"], fields[b"build"])
PY
)"
if [[ "${1:-}" == "--print-version" ]]; then
    printf '%s\n' "$seqdeck_version_fields"
    exit 0
fi
read -r seqdeck_version seqdeck_build <<< "$seqdeck_version_fields"
for notice in LICENSE docs/third-party.md; do
    [[ -f "$notice" ]] || { echo "Missing required bundle notice: $notice" >&2; exit 1; }
done
./scripts/swift.sh build -c release
seqdeck_bin="$(./scripts/swift.sh build -c release --show-bin-path)"
seqdeck_app="${1:-$PWD/dist/SeqDeck-Development.app}"
/usr/bin/python3 -I - "$seqdeck_app" <<'PYGUARD'
from pathlib import Path
import subprocess, sys
exe = str(Path(sys.argv[1]).resolve() / 'Contents/MacOS/SeqDeck')
commands = subprocess.check_output(['ps', '-axo', 'comm='], text=True).splitlines()
if exe in [line.strip() for line in commands]:
    raise SystemExit('Refusing to replace a running app bundle: ' + sys.argv[1])
PYGUARD
mkdir -p "$seqdeck_app/Contents/MacOS" "$seqdeck_app/Contents/Resources"
cp "$seqdeck_bin/SeqDeck" "$seqdeck_app/Contents/MacOS/.SeqDeck-new"
mv -f "$seqdeck_app/Contents/MacOS/.SeqDeck-new" "$seqdeck_app/Contents/MacOS/SeqDeck"
cp Sources/SeqDeckCore/Enzymes.tsv "$seqdeck_app/Contents/Resources/Enzymes.tsv"
cp Sources/CEdlib/LICENSE "$seqdeck_app/Contents/Resources/edlib-LICENSE"
cp Sources/CKsw2/LICENSE.txt "$seqdeck_app/Contents/Resources/ksw2-LICENSE"
cp docs/biopython-license.rst "$seqdeck_app/Contents/Resources/biopython-license.rst"
cp LICENSE docs/third-party.md "$seqdeck_app/Contents/Resources/"
/usr/bin/xcrun swift scripts/make-icon.swift "$PWD/.build/SeqDeck.iconset"
iconutil -c icns .build/SeqDeck.iconset -o "$seqdeck_app/Contents/Resources/SeqDeck.icns"
cat > "$seqdeck_app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>SeqDeck</string>
<key>CFBundleIdentifier</key><string>com.chasekayrouz.seqdeck.development</string>
<key>CFBundleName</key><string>SeqDeck Development</string>
<key>CFBundleDisplayName</key><string>SeqDeck Development</string>
<key>CFBundleIconFile</key><string>SeqDeck</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$seqdeck_version</string>
<key>CFBundleVersion</key><string>$seqdeck_build</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSHumanReadableCopyright</key><string>Copyright © 2026 Chase Kayrouz. MIT License.</string>
<key>CFBundleDocumentTypes</key><array>
<dict>
<key>CFBundleTypeName</key><string>DNA Sequence File</string>
<key>CFBundleTypeRole</key><string>Viewer</string>
<key>LSHandlerRank</key><string>Alternate</string>
<key>CFBundleTypeExtensions</key><array>
<string>gb</string><string>gbk</string><string>genbank</string><string>ape</string>
<string>fasta</string><string>fa</string><string>fas</string><string>fna</string><string>ffn</string><string>seq</string>
<string>dna</string>
</array>
</dict>
<dict>
<key>CFBundleTypeName</key><string>SnapGene DNA File</string>
<key>CFBundleTypeRole</key><string>Viewer</string>
<key>LSHandlerRank</key><string>Alternate</string>
<key>LSItemContentTypes</key><array><string>com.gslbiotech.dna</string></array>
</dict>
<dict>
<key>CFBundleTypeName</key><string>SeqDeck Bundle</string>
<key>CFBundleTypeRole</key><string>Editor</string>
<key>LSHandlerRank</key><string>Owner</string>
<key>LSItemContentTypes</key><array><string>com.chasekayrouz.seqdeck.bundle</string></array>
</dict>
</array>
<key>UTExportedTypeDeclarations</key><array>
<dict>
<key>UTTypeIdentifier</key><string>com.chasekayrouz.seqdeck.bundle</string>
<key>UTTypeDescription</key><string>SeqDeck Bundle</string>
<key>UTTypeConformsTo</key><array><string>public.data</string></array>
<key>UTTypeTagSpecification</key><dict>
<key>public.filename-extension</key><array><string>seqdeck</string></array>
</dict>
</dict>
</array>
</dict></plist>
PLIST
# Use the daily-use bundle identity when packaging the release name.
if [[ "$(basename "$seqdeck_app")" == "SeqDeck.app" ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.chasekayrouz.seqdeck' "$seqdeck_app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName SeqDeck' "$seqdeck_app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName SeqDeck' "$seqdeck_app/Contents/Info.plist"
fi
codesign --force --sign - "$seqdeck_app"
printf '\nBuilt %s\n' "$seqdeck_app"
