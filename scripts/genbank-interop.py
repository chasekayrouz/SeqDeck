#!/usr/bin/env python3
"""Offline Biopython oracle for the committed public GenBank corpus.

Use --refresh only after reviewing fixture changes; --check is read-only.
Biopython is a development dependency, never a SeqDeck runtime dependency.
"""
import argparse
import json
import warnings
import hashlib
from pathlib import Path
from Bio import __version__ as biopython_version, SeqIO
from Bio.SeqFeature import CompoundLocation, ExactPosition

root = Path(__file__).resolve().parent.parent
corpus = root / "Fixtures/PublicGenBank"
reference = corpus / "biopython-reference.json"


def snapshot():
    records = []
    for path in sorted(corpus.glob("*.gb")):
        record = SeqIO.read(path, "genbank")
        features = []
        for feature in record.features:
            location = feature.location
            parts = location.parts if isinstance(location, CompoundLocation) else [location]
            features.append({
                "type": feature.type,
                "operator": location.operator if isinstance(location, CompoundLocation) else "span",
                "segments": [
                    {"start": int(part.start), "end": int(part.end), "strand": part.strand,
                     "remote": part.ref is not None,
                     "partialStart": type(part.start).__name__ != "ExactPosition",
                     "partialEnd": type(part.end).__name__ != "ExactPosition"}
                    for part in parts if part is not None
                ],
                "qualifiers": [{"key": key, "values": values} for key, values in feature.qualifiers.items()],
            })
        records.append({"file": path.name, "name": record.name, "id": record.id,
                        "topology": record.annotations.get("topology", "unknown"),
                        "bases": str(record.seq).upper(), "features": features})
    return {"biopythonVersion": biopython_version, "records": records}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--refresh", action="store_true", help="rewrite the committed reference after review")
    parser.add_argument("--check", action="store_true", help="compare installed Biopython against committed reference")
    parser.add_argument("--exports", type=Path, help="independently check current-record exports against model manifests")
    args = parser.parse_args()
    if args.exports:
        for path in sorted(args.exports.glob("*.gb")):
            manifest = path.with_suffix(".json")
            if not manifest.exists():
                continue
            expected = json.loads(manifest.read_text())
            with warnings.catch_warnings(record=True) as observed:
                warnings.simplefilter("always")
                record = SeqIO.read(path, "genbank")
            for warning in observed:
                print(f"PARSER WARNING {path.name}: {warning.message}")
            assert not observed, f"Unexpected parser warnings in {path}"
            assert str(record.seq) == expected["bases"], path
            if expected["definition"]:
                # Bio.SeqIO removes the conventional terminal DEFINITION period.
                assert record.description == expected["definition"].removesuffix("."), path
            assert record.annotations.get("topology", "unknown") == expected["topology"], path
            assert len(record.features) == len(expected["features"]), path
            names = record.annotations.get("structured_comment", {}).get("SeqDeck-Names")
            if names:
                assert names["Version"] == "1", path
                assert json.loads(names["Record name"]) == expected["name"], path
                assert json.loads(names["Full locus"]) == expected["locus"], path
                assert record.name == "SeqDeck_" + hashlib.sha256(expected["locus"].encode()).hexdigest()[:12], path
            else:
                assert record.annotations.get("comment", "") == "SeqDeck record name: " + expected["name"], path
                if "locus" in expected:
                    assert record.name == expected["locus"], path
            if expected.get("accession"):
                assert record.annotations["accessions"] == expected["accession"].split(), path
                assert record.id == expected["version"], path
            for feature, want in zip(record.features, expected["features"]):
                assert feature.type == want["type"], path
                segments = [{"start": int(p.start), "end": int(p.end), "strand": p.strand} for p in feature.location.parts if p.ref is None and int(p.start) != int(p.end)]
                assert segments == want["segments"], (path, segments, want["segments"])
                partial = [type(p.start) is not ExactPosition or type(p.end) is not ExactPosition for p in feature.location.parts if p.ref is None and int(p.start) != int(p.end)]
                assert partial == want["partial"], path
                if ":" in want["rawLocation"]:
                    assert feature.location.ref == want["rawLocation"].split(":")[0], path
                if "^" in want["rawLocation"]:
                    assert len(feature.location) == 0, path
                qualifiers = {}
                for q in want["qualifiers"]:
                    qualifiers.setdefault(q["key"], []).append(q["value"] if q["value"] is not None else "")
                assert feature.qualifiers == qualifiers, (path, feature.qualifiers, qualifiers)
            print(f"PASS independent export: {path.name}, {len(record)} bp / {len(record.features)} features; no parser warnings")
        return
    actual = snapshot()
    if args.refresh:
        reference.write_text(json.dumps(actual, indent=2, ensure_ascii=False) + "\n")
    if args.check:
        expected = json.loads(reference.read_text())
        if actual != expected:
            raise SystemExit("Biopython reference differs; review parser version and fixture data before refreshing")
    count = sum(len(record["features"]) for record in actual["records"])
    print(f"Biopython {biopython_version}: {len(actual['records'])} records, {count} features; reference "
          + ("updated" if args.refresh else "matched" if args.check else "generated"))


if __name__ == "__main__":
    main()
