import Foundation

/// One end of a contiguous region moving while the other stays put: a selection handle
/// or a feature boundary being dragged. Pure, transient coordinates; nothing is written.
///
/// The moving end is a signed extent from the fixed base, so on circular DNA a drag keeps
/// growing in the direction it travels (crossing the origin) rather than flipping to the
/// shorter arc. Linear and unestablished topologies clamp to the molecule's ends.
public struct EndpointDrag: Equatable, Sendable {
    public enum End: Equatable, Sendable { case start, end }
    public let length: Int
    public let circular: Bool
    /// Zero-based base that stays put (the opposite end of the region).
    public let anchor: Int
    /// Signed distance from `anchor` to the moving base.
    public private(set) var extent: Int
    /// Selections may pass over their fixed end (the handles swap roles). Feature
    /// boundaries may not, so a feature keeps at least one base and its orientation.
    public let allowsCrossing: Bool
    private let forward: Bool

    public init(region: SequenceRegion, moving end: End, circular: Bool, allowsCrossing: Bool) {
        length = region.length; self.circular = circular; self.allowsCrossing = allowsCrossing
        forward = end == .end
        anchor = end == .end ? region.start : region.endInclusive
        extent = end == .end ? region.count - 1 : -(region.count - 1)
    }
    /// The zero-based base under the moving end.
    public var movingBase: Int { circular ? ((anchor + extent) % length + length) % length : anchor + extent }
    /// Which end of `region` the moving base currently is (it changes after crossing).
    public var movingEnd: End { extent > 0 || (extent == 0 && forward) ? .end : .start }
    public var region: SequenceRegion {
        let start = extent >= 0 ? anchor : ((anchor + extent) % length + length) % length
        // Clamping in `move` keeps every extent inside the molecule.
        return SequenceRegion(start: start, count: abs(extent) + 1, length: length, circular: circular)!
    }
    /// Moves the free end to the base under the pointer and returns the new region.
    @discardableResult public mutating func move(to base: Int) -> SequenceRegion {
        let target = min(max(base, 0), length - 1)
        var proposed: Int
        if circular {
            // Travel the shorter way from where the end is now; continuous pointer moves
            // therefore accumulate across the origin.
            var delta = ((target - movingBase) % length + length) % length
            if delta > length / 2 { delta -= length }
            proposed = extent + delta
        } else { proposed = target - anchor }
        let lower = circular ? -(length - 1) : -anchor, upper = circular ? length - 1 : length - 1 - anchor
        proposed = min(max(proposed, allowsCrossing || !forward ? lower : 0), allowsCrossing || forward ? upper : 0)
        extent = proposed
        return region
    }
}

extension AnnotationForms {
    /// The region a draggable feature occupies and its strand; nil for locations that
    /// `resizeBlocker` refuses.
    public static func resizableRegion(_ feature: SequenceFeature, length: Int, topology: Topology) -> (region: SequenceRegion, reverse: Bool)? {
        guard resizeBlocker(feature, length: length, topology: topology) == nil,
              let span = simpleLocation(feature, length: length, topology: topology) else { return nil }
        let count = span.start <= span.end ? span.end - span.start + 1 : length - span.start + 1 + span.end
        guard let region = SequenceRegion(start: span.start - 1, count: count, length: length, circular: topology == .circular) else { return nil }
        return (region, span.reverse)
    }
    /// Why a feature's ends cannot be dragged, or nil when they can. Only the shapes the
    /// annotation editor writes are draggable; everything else is preserved exactly.
    public static func resizeBlocker(_ feature: SequenceFeature, length: Int, topology: Topology) -> String? {
        if simpleLocation(feature, length: length, topology: topology) == nil {
            if feature.location.hasUnresolvedParts { return "Remote or unresolved location parts are preserved exactly and can't be dragged." }
            let segments = feature.location.segments
            if segments.isEmpty { return "A between-base site has no extent to resize." }
            if segments.contains(where: \.partial) { return "Partial (< or >) ends are preserved exactly and can't be dragged." }
            return "Only a single span, or a circular origin-spanning join, can be resized by dragging. This location is preserved exactly."
        }
        if feature.qualifiers.contains(where: { ["transl_except", "exception", "ribosomal_slippage"].contains($0.key) }) {
            return "Translation-exception features keep their coordinates."
        }
        return nil
    }
    /// A copy of a draggable feature covering one-based inclusive `start...end` on its
    /// existing strand (start after end crosses the origin of circular DNA). Unchanged
    /// coordinates return the feature untouched, keeping its exact location spelling.
    public static func resizing(_ feature: SequenceFeature, start: Int, end: Int, length: Int, topology: Topology) throws -> SequenceFeature {
        if let reason = resizeBlocker(feature, length: length, topology: topology) { throw SeqDeckError.message(reason) }
        guard let span = simpleLocation(feature, length: length, topology: topology) else { throw SeqDeckError.message("This location can't be resized.") }
        if span.start == start && span.end == end { return feature }
        let text = try location(start: start, end: end, reverse: span.reverse, length: length, topology: topology)
        return feature.replacing(rawLocation: text, location: try LocationParser.parse(text, length: length))
    }
}
