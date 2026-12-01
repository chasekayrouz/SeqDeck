// Protein and melting-temperature calculations adapt Biopython 1.85 ProtParam,
// IsoelectricPoint, MeltingTemp and IUPACData masses (Biopython License Agreement
// or BSD 3-Clause).
import Foundation

/// Properties of a DNA-derived protein. Formulas match Biopython 1.85 ProtParam so values
/// can be checked independently; the assumptions are shown wherever values are displayed.
public struct ProteinProperties: Equatable, Sendable {
    public let length: Int
    /// Average mass in daltons: free amino-acid masses minus one water per peptide bond.
    public let molecularWeight: Double
    public let isoelectricPoint: Double
    /// M⁻¹cm⁻¹ at 280 nm (Pace et al. 1995): all cysteines reduced, and all pairs as cystines.
    public let extinctionReduced: Int
    public let extinctionCystines: Int
    public static let assumptions = "Average masses; pI by bisection with Bjellqvist-style pK values (as Biopython ProtParam); ε₂₈₀ = 5,500·W + 1,490·Y (+125 per cystine). A terminal stop and residues after it are excluded; unknown residues (X) make values unavailable."

    private static let masses: [Character: Double] = [
        "A": 89.0932, "C": 121.1582, "D": 133.1027, "E": 147.1293, "F": 165.1891, "G": 75.0666, "H": 155.1546, "I": 131.1729,
        "K": 146.1876, "L": 131.1729, "M": 149.2113, "N": 132.1179, "P": 115.1305, "Q": 146.1445, "R": 174.201, "S": 105.0926,
        "T": 119.1192, "V": 117.1463, "W": 204.2252, "Y": 181.1885
    ]
    private static let water = 18.0153
    private static let positive: [Character: Double] = ["K": 10.0, "R": 12.0, "H": 5.98]
    private static let negative: [Character: Double] = ["D": 4.05, "E": 4.45, "C": 9.0, "Y": 10.0]
    private static let nTerminal: [Character: Double] = ["A": 7.59, "M": 7.0, "S": 6.93, "P": 8.36, "T": 6.82, "V": 7.44, "E": 7.7]
    private static let cTerminal: [Character: Double] = ["D": 4.55, "E": 4.75]

    /// Returns nil for an empty protein or one containing an unknown residue.
    public init?(protein: String) {
        var residues = Array(protein)
        if let stop = residues.firstIndex(of: "*") { residues = Array(residues[..<stop]) }
        guard !residues.isEmpty, residues.allSatisfy({ Self.masses[$0] != nil }) else { return nil }
        length = residues.count
        molecularWeight = residues.reduce(0) { $0 + Self.masses[$1]! } - Double(residues.count - 1) * Self.water
        let counts = Dictionary(residues.map { ($0, 1) }, uniquingKeysWith: +)
        let tryptophan = counts["W"] ?? 0, tyrosine = counts["Y"] ?? 0, cysteine = counts["C"] ?? 0
        extinctionReduced = 5500 * tryptophan + 1490 * tyrosine
        extinctionCystines = extinctionReduced + 125 * (cysteine / 2)
        let nPK = Self.nTerminal[residues.first!] ?? 7.5, cPK = Self.cTerminal[residues.last!] ?? 3.55
        func charge(_ pH: Double) -> Double {
            var positive = 1 / (pow(10, pH - nPK) + 1), negative = 1 / (pow(10, cPK - pH) + 1)
            for (residue, pK) in Self.positive { positive += Double(counts[residue] ?? 0) / (pow(10, pH - pK) + 1) }
            for (residue, pK) in Self.negative { negative += Double(counts[residue] ?? 0) / (pow(10, pK - pH) + 1) }
            return positive - negative
        }
        // Biopython's bisection from pH 7.775 within [4.05, 12], step for step. The
        // bracket widens only for proteins whose pI lies outside it, where Biopython
        // would report the bound instead.
        var low = 4.05, high = 12.0, pH = 7.775
        if charge(high) > 0 { while charge(high) > 0 && high < 14 { low = high; high += 1 }; pH = (low + high) / 2 }
        else if charge(low) < 0 { while charge(low) < 0 && low > 0 { high = low; low -= 1 }; pH = (low + high) / 2 }
        while high - low > 0.0001 {
            if charge(pH) > 0 { low = pH } else { high = pH }
            pH = (low + high) / 2
        }
        isoelectricPoint = pH
    }
}

/// Nearest-neighbour duplex melting temperature for a short selection (SantaLucia 1998
/// unified parameters, entropy salt correction), as Biopython Tm_NN with DNA_NN3.
public enum MeltingTemperature {
    public static let sodiumMillimolar = 50.0
    public static let strandNanomolar = 250.0
    public static let supportedLengths = 8...60
    public static let assumptions = "SantaLucia (1998) nearest-neighbour; 50 mM Na⁺, no Mg²⁺; 250 nM of each strand; perfect complement; 8–60 bp."
    // ΔH (kcal/mol), ΔS (cal/K·mol) for 5′XY3′/3′X′Y′5′ stacks.
    private static let stacks: [String: (Double, Double)] = [
        "AA": (-7.9, -22.2), "TT": (-7.9, -22.2), "AT": (-7.2, -20.4), "TA": (-7.2, -21.3),
        "CA": (-8.5, -22.7), "TG": (-8.5, -22.7), "GT": (-8.4, -22.4), "AC": (-8.4, -22.4),
        "CT": (-7.8, -21.0), "AG": (-7.8, -21.0), "GA": (-8.2, -22.2), "TC": (-8.2, -22.2),
        "CG": (-10.6, -27.2), "GC": (-9.8, -24.4), "GG": (-8.0, -19.9), "CC": (-8.0, -19.9)
    ]
    /// Celsius, or nil outside the supported length or when any base is ambiguous.
    public static func celsius(_ bases: [UInt8]) -> Double? {
        guard supportedLengths.contains(bases.count), bases.allSatisfy({ [65, 67, 71, 84].contains($0) }) else { return nil }
        let text = String(decoding: bases, as: UTF8.self), letters = Array(text)
        var enthalpy = 0.0, entropy = 0.0
        for end in [letters.first!, letters.last!] {
            if end == "A" || end == "T" { enthalpy += 2.3; entropy += 4.1 } else { enthalpy += 0.1; entropy += -2.8 }
        }
        for i in 0..<(letters.count - 1) {
            let stack = stacks[String(letters[i...i + 1])]!
            enthalpy += stack.0; entropy += stack.1
        }
        entropy += 0.368 * Double(bases.count - 1) * log(sodiumMillimolar / 1000)
        let selfComplementary = DNAAlphabet.reverseComplement(bases) == bases
        let concentration: Double
        if selfComplementary { entropy += -1.4; concentration = strandNanomolar * 1e-9 }
        else { concentration = (strandNanomolar - strandNanomolar / 2) * 1e-9 }
        return 1000 * enthalpy / (entropy + 1.987 * log(concentration)) - 273.15
    }
}

/// An open reading frame: start codon through stop codon in one frame and strand.
public struct OpenReadingFrame: Identifiable, Equatable, Sendable {
    public var id: String { "\(reverse ? "-" : "+")\(start):\(count)" }
    /// Zero-based first reference base of the ORF's span (its 3′ stop end on the
    /// reverse strand); the span may cross a circular origin.
    public let start: Int
    /// Bases including the stop codon.
    public let count: Int
    public let reverse: Bool
    /// Reading frame 1–3 counted from the first base of the strand that is read.
    public let frame: Int
    /// Residues without the terminal stop.
    public let protein: String
    public var aminoAcids: Int { protein.count }
    /// One-based inclusive INSDC location for annotation.
    public func location(length: Int, topology: Topology) throws -> String {
        try AnnotationForms.location(start: start + 1, end: (start + count - 1) % length + 1, reverse: reverse, length: length, topology: topology)
    }
}

/// Finds complete ORFs (start through stop) of at least `minimumCodons` residues,
/// excluding the stop. Starts are ATG for table 1 and ATG, GTG or TTG for table 11;
/// the first start after a stop opens the ORF, so nested starts are not reported.
/// Circular DNA is read as a cycle (ORFs may cross the origin but never exceed the
/// circle); linear ends without a stop are incomplete and not reported.
public enum ORFFinder {
    public static let defaultMinimum = 75
    public static func find(_ dna: [UInt8], circular: Bool, minimumCodons: Int = defaultMinimum, table: Int = 11) throws -> [OpenReadingFrame] {
        let n = dna.count
        guard n >= 6 else { return [] }
        let alternativeStarts = table == 11
        func isStart(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> Bool { // ATG, GTG, TTG
            b == 84 && c == 71 && (a == 65 || (alternativeStarts && (a == 71 || a == 84)))
        }
        var result = [OpenReadingFrame]()
        for reverse in [false, true] {
            let strand = reverse ? DNAAlphabet.reverseComplement(dna) : dna
            // A reading cycle visits codons p, p+3, …; on a circle whose length is not a
            // multiple of three, the three frames are one cycle of n codons.
            let cycles: [(first: Int, steps: Int)] = !circular ? (0..<3).map { ($0, (n - $0) / 3) }
                : n % 3 == 0 ? (0..<3).map { ($0, n / 3) } : [(0, n)]
            for cycle in cycles where cycle.steps > 0 {
                var position = cycle.first
                if circular {
                    // Begin after a stop so every ORF is read whole; no stop means none is complete.
                    var found = false
                    for step in 0..<cycle.steps {
                        if step & 0xFFFF == 0 { try Task.checkCancellation() }
                        if Translation.residue(strand[position], strand[(position + 1) % n], strand[(position + 2) % n]) == "*" { found = true; break }
                        position = (position + 3) % n
                    }
                    guard found else { continue }
                    position = (position + 3) % n
                }
                var openStep: Int?, openPosition = 0
                var protein = [Character]()
                for step in 0..<cycle.steps {
                    if step & 0xFFFF == 0 { try Task.checkCancellation() }
                    let a = strand[position], b = strand[(position + 1) % n], c = strand[(position + 2) % n]
                    let residue = Translation.residue(a, b, c)
                    if let first = openStep {
                        if residue == "*" {
                            let count = (step - first + 1) * 3
                            if protein.count >= minimumCodons && count <= n {
                                let start = reverse ? ((n - openPosition - count) % n + n) % n : openPosition
                                result.append(OpenReadingFrame(start: start, count: count, reverse: reverse, frame: openPosition % 3 + 1, protein: String(protein)))
                            }
                            openStep = nil; protein.removeAll(keepingCapacity: true)
                        } else { protein.append(residue) }
                    } else if isStart(a, b, c) {
                        openStep = step; openPosition = position; protein = ["M"]
                    }
                    position += 3
                    if position >= n { position -= n }
                }
            }
        }
        return result.sorted { ($0.start, $0.reverse ? 1 : 0, $0.count) < ($1.start, $1.reverse ? 1 : 0, $1.count) }
    }
}

/// Translation of arbitrary bases in one frame (display only; never stored).
public enum FrameTranslation {
    /// Residues for consecutive codons of `bases`, read 5′→3′; a trailing partial codon is ignored.
    public static func translate(_ bases: [UInt8]) -> String {
        guard bases.count >= 3 else { return "" }
        return String(stride(from: 0, to: bases.count - 2, by: 3).map { Translation.residue(bases[$0], bases[$0 + 1], bases[$0 + 2]) })
    }
}
