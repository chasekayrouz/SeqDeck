import Foundation
import CKsw2

/// Global affine refinement of a discovered placement. Costs are minimized:
/// match 0, mismatch 4, gap length k = 5 + k (first base 6, extension 1).
/// No wildcard scoring: IUPAC characters compare literally, as in the seed engine.
enum AffineAlignment {
    static let mismatch = 4, opening = 6, extensionCost = 1
    struct Result {
        let cost: Int
        let path: [UInt8] // 0 paired, 1 consumes query, 2 consumes reference
    }
    private static let alphabet = Array("ACGTRYSWKMBDHVN".utf8)
    private static let matrix: [Int8] = (0..<225).map { $0 / 15 == $0 % 15 ? 0 : -4 }

    /// A unit-edit path of distance d supplies an affine upper bound 6*d.
    /// With nonnegative costs and extension cost 1, any better path's diagonal
    /// excursion is at most its cost. Widen until the score proves the band exact;
    /// never silently return a heuristic/narrow-band path.
    static func align(query: [UInt8], reference: [UInt8], unitDistance: Int, traceback: Bool) throws -> Result {
        try Task.checkCancellation()
        guard !query.isEmpty, !reference.isEmpty, unitDistance >= 0 else {
            throw SeqDeckError.message("Invalid affine alignment input.")
        }
        let encoding = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { ($0.element, UInt8($0.offset)) })
        guard query.allSatisfy({ encoding[$0] != nil }), reference.allSatisfy({ encoding[$0] != nil }) else {
            throw SeqDeckError.message("Invalid affine alignment alphabet.")
        }
        let q = query.map { encoding[$0]! }, r = reference.map { encoding[$0]! }
        let maximum = max(q.count, r.count)
        var width = min(maximum, max(abs(q.count-r.count), 16))
        while true {
            try Task.checkCancellation()
            // Bound native allocation and work per call, including cancellability.
            // Refuse oversized work explicitly instead of reverting to unit gaps.
            let cells = min(q.count, 2*width+1) * r.count
            guard cells <= 100_000_000 else {
                throw SeqDeckError.message("Affine alignment exceeds the work limit for these divergent sequences. Compare a shorter region or partial read.")
            }
            let score = q.withUnsafeBufferPointer { qb in r.withUnsafeBufferPointer { rb in
                matrix.withUnsafeBufferPointer { mb in
                    ksw_gg(nil, Int32(q.count), qb.baseAddress, Int32(r.count), rb.baseAddress,
                           15, mb.baseAddress, 5, 1, Int32(width), nil, nil, nil)
                }
            } }
            try Task.checkCancellation()
            let cost = -Int(score)
            if cost <= width || width == maximum {
                guard cost >= 0, cost <= opening * unitDistance else {
                    throw SeqDeckError.message("Affine alignment score exceeds its seed bound.")
                }
                guard traceback else { return Result(cost: cost, path: []) }
                var capacity: Int32 = 0, count: Int32 = 0
                var cigar: UnsafeMutablePointer<UInt32>?
                defer { free(cigar) }
                let traced = q.withUnsafeBufferPointer { qb in r.withUnsafeBufferPointer { rb in
                    matrix.withUnsafeBufferPointer { mb in
                        ksw_gg(nil, Int32(q.count), qb.baseAddress, Int32(r.count), rb.baseAddress,
                               15, mb.baseAddress, 5, 1, Int32(width), &capacity, &count, &cigar)
                    }
                } }
                try Task.checkCancellation()
                guard traced == score, let cigar, count > 0 else { throw SeqDeckError.message("Affine traceback failed.") }
                var path = [UInt8]()
                path.reserveCapacity(q.count+r.count)
                for packed in UnsafeBufferPointer(start: cigar, count: Int(count)) {
                    let op = UInt8(packed & 15), length = Int(packed >> 4)
                    guard op <= 2, length > 0, path.count+length <= q.count+r.count else {
                        throw SeqDeckError.message("Invalid affine alignment path.")
                    }
                    path.append(contentsOf: repeatElement(op, count: length))
                }
                // Independently account and score the native CIGAR before publishing it.
                var qi = 0, ri = 0, checkedCost = 0, previous: UInt8 = 0
                for op in path {
                    if op == 0 {
                        guard qi < q.count, ri < r.count else { throw SeqDeckError.message("Invalid affine paired column.") }
                        checkedCost += q[qi] == r[ri] ? 0 : mismatch; qi += 1; ri += 1
                    } else {
                        checkedCost += previous == op ? extensionCost : opening
                        if op == 1 { qi += 1 } else { ri += 1 }
                    }
                    previous = op
                }
                guard qi == q.count, ri == r.count, checkedCost == cost else {
                    throw SeqDeckError.message("Affine alignment failed input/score accounting.")
                }
                return Result(cost: cost, path: path)
            }
            width = min(maximum, max(width+1, min(cost, opening*unitDistance)))
        }
    }
}
