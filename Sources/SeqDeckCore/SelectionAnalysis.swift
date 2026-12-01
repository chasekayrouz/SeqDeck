import Foundation

/// Inspector readout for a selected CDS: properties of the protein derived from the stored
/// DNA (never a stored /translation), or exactly why none are given.
public enum ProteinReadout: Equatable, Sendable {
    /// Caveats qualify the values (partial CDS, internal stop, no Trp/Tyr); they never replace them.
    case available(ProteinProperties, caveats: [String])
    case unavailable(String)
}

/// Inspector readout for a short base selection.
public enum MeltingReadout: Equatable, Sendable {
    case celsius(Double, selfComplementary: Bool)
    case unavailable(String)
}

/// Selection analysis for display; values are recomputed from stored DNA and never saved.
public enum SelectionAnalysis {
    /// nil for features that are not CDS. Positions in messages are one-based.
    public static func protein(_ feature: SequenceFeature, dna: [UInt8]) -> ProteinReadout? {
        guard let translation = Translation.evaluate(feature, dna: dna) else { return nil }
        return protein(feature, translation: translation)
    }
    public static func proteinCancellable(_ feature: SequenceFeature, dna: [UInt8]) throws -> ProteinReadout? {
        guard let translation = try Translation.evaluateCancellable(feature, dna: dna) else { return nil }
        try Task.checkCancellation()
        let result = protein(feature, translation: translation)
        try Task.checkCancellation()
        return result
    }
    private static func protein(_ feature: SequenceFeature, translation: FeatureTranslation) -> ProteinReadout {
        guard let derived = translation.derived else { return .unavailable("Translation unavailable: " + translation.message) }
        let residues = Array(derived)
        let stop = residues.firstIndex(of: "*")
        let product = residues[..<(stop ?? residues.count)]
        if let first = product.firstIndex(of: "X") {
            let more = product.filter { $0 == "X" }.count - 1
            return .unavailable("Ambiguous codon at \(describe(translation.codons[first].positions)) (codon \(first + 1))"
                + (more > 0 ? " and \(more) more" : "") + "; values are unavailable.")
        }
        guard let properties = ProteinProperties(protein: derived) else {
            return .unavailable(stop == 0 ? "The first codon is a stop codon; there are no residues." : "No complete codon to translate.")
        }
        var caveats = [String]()
        if let stop, stop < residues.count - 1 {
            caveats.append("Internal stop at codon \(stop + 1) of \(residues.count); values describe residues 1–\(stop) only.")
        }
        let partial = feature.location.partialEnds
        if partial.start || partial.end { caveats.append("Partial CDS; values describe the annotated residues only.") }
        if properties.extinctionReduced == 0 { caveats.append("No Trp or Tyr, so A₂₈₀ is not a reliable measure of concentration.") }
        return .available(properties, caveats: caveats)
    }

    /// Duplex Tm of one contiguous selection (both strands give the same duplex).
    public static func meltingTemperature(_ selection: SequenceSelection, dna: [UInt8]) -> MeltingReadout {
        if let reason = selection.copyUnavailable { return .unavailable(reason) }
        guard let region = selection.region else {
            return .unavailable("Tm needs one contiguous selection; this one has \(selection.ranges.count) pieces.")
        }
        guard region.length == dna.count else { return .unavailable("The selection does not belong to this sequence.") }
        let lengths = MeltingTemperature.supportedLengths
        guard lengths.contains(region.count) else {
            return .unavailable("Tm is calculated for \(lengths.lowerBound)–\(lengths.upperBound) bp; \(region.count.formatted()) bp selected.")
        }
        let bases = region.ranges.flatMap { dna[$0] }
        let ambiguous = bases.indices.filter { ![65, 67, 71, 84].contains(bases[$0]) }
        if let first = ambiguous.first {
            return .unavailable("Ambiguous base \(Character(UnicodeScalar(bases[first]))) at \((region.start + first) % region.length + 1)"
                + (ambiguous.count > 1 ? " and \(ambiguous.count - 1) more" : "") + "; Tm needs A, C, G and T only.")
        }
        guard let celsius = MeltingTemperature.celsius(bases) else { return .unavailable("Tm could not be calculated for this selection.") }
        return .celsius(celsius, selfComplementary: DNAAlphabet.reverseComplement(bases) == bases)
    }

    /// One-based reference positions, e.g. "bases 100–102" or "bases 100, 201–202".
    static func describe(_ positions: [Int]) -> String {
        var runs = [ClosedRange<Int>]()
        for position in positions.sorted() {
            if let last = runs.last, last.upperBound + 1 == position { runs[runs.count - 1] = last.lowerBound...position }
            else { runs.append(position...position) }
        }
        let text = runs.map { $0.count == 1 ? "\($0.lowerBound + 1)" : "\($0.lowerBound + 1)–\($0.upperBound + 1)" }.joined(separator: ", ")
        return (positions.count == 1 ? "base " : "bases ") + text
    }
}

extension RecordVersion {
    /// Display-only form of this snapshot for read-only maps and feature lists: the record's
    /// identity and library placement from `placement`, this version's content, and this
    /// version's ID as `versionID`. Writes are bound to the current version, so a historical
    /// snapshot can never serve as an editing baseline.
    public func displayRecord(placement: RecordSummary) -> DNARecord {
        let summary = RecordSummary(id: recordID, folderID: placement.folderID, name: content.name, folderPath: placement.folderPath,
                                    length: content.bases.utf8.count, sourceName: placement.sourceName, importedAt: placement.importedAt,
                                    deletedAt: placement.deletedAt, currentVersionID: id, topology: content.topology,
                                    featureCount: content.features.count, modifiedAt: createdAt, definition: content.metadata?.definition ?? "")
        return DNARecord(summary: summary, bases: content.bases, originalHeader: content.originalHeader, sha256: sha256,
                         topology: content.topology, metadata: content.metadata, features: content.features, notes: content.notes)
    }
}
