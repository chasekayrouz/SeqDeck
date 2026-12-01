import Foundation

/// Presentation rules for the virtual gel that do not depend on a drawing surface.
public enum GelPresentation {
    /// Indices of the size labels that fit beside a lane without overlapping, in ascending
    /// order. Higher `priorities` claim space first (reference bands, then the lane's ends),
    /// then earlier positions; a label needs `spacing` from every accepted one.
    public static func labelIndices(positions: [Double], priorities: [Int], spacing: Double) -> [Int] {
        precondition(positions.count == priorities.count)
        var accepted = [Double](), chosen = [Int]()
        for index in positions.indices.sorted(by: { (-priorities[$0], $0) < (-priorities[$1], $1) }) {
            let y = positions[index]
            guard accepted.allSatisfy({ abs($0 - y) >= spacing }) else { continue }
            accepted.append(y); chosen.append(index)
        }
        return chosen.sorted()
    }

    /// Band opacity that rises gently with DNA mass: `floor` for a trace, 1 for the
    /// heaviest band, square-root compressed in between. Missing or non-positive mass
    /// reads as the midpoint, so ladders without published masses look uniform.
    public static func brightness(mass: Double?, maximum: Double, floor: Double = 0.55) -> Double {
        guard let mass, mass > 0, maximum > 0 else { return (1 + floor) / 2 }
        return floor + (1 - floor) * min(1, (mass / maximum).squareRoot())
    }
}

extension GelBand {
    /// Comparable DNA mass in the band: the vendor's ng for ladders; for one record's
    /// equimolar digest fragments, total base pairs (mass is proportional to length).
    public var relativeMass: Double? { nanograms ?? (digestFragmentIDs.isEmpty ? nil : Double(sizes.reduce(0, +))) }
}

extension DigestResult {
    /// A circular molecule with no cut. Supercoiled, nicked and relaxed circles do not
    /// migrate as linear DNA of the same length, and SeqDeck does not model them.
    public var isUncutCircle: Bool { topology == .circular && cuts.isEmpty }
}

extension DNALadder {
    /// Name without a trailing "DNA Ladder" or "Markers", for narrow lane captions.
    public var shortName: String {
        for suffix in [" DNA Ladder", " Markers"] where name.hasSuffix(suffix) { return String(name.dropLast(suffix.count)) }
        return name
    }
}
