import AppKit
import SwiftUI
import SeqDeckCore

/// A thin native-looking divider that resizes an adjacent pane. Sizes are stored as
/// display preferences only.
struct PaneDivider: View {
    enum Orientation { case vertical, horizontal } // vertical line resizes width
    let orientation: Orientation
    @Binding var size: Double
    let range: ClosedRange<Double>
    /// True when dragging toward the pane (left or up) should grow it.
    var growsTowardStart = true
    @State private var origin: Double?
    @State private var hovering = false
    var body: some View {
        let vertical = orientation == .vertical
        Rectangle().fill(Color(nsColor: .separatorColor))
            .frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
            .overlay {
                Color.clear
                    .frame(width: vertical ? 9 : nil, height: vertical ? nil : 9)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        guard inside != hovering else { return }
                        hovering = inside
                        if inside { (vertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() } else { NSCursor.pop() }
                    }
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { value in
                            if origin == nil { origin = size }
                            let delta = vertical ? value.translation.width : value.translation.height
                            size = min(range.upperBound, max(range.lowerBound, origin! + (growsTowardStart ? -delta : delta)))
                        }
                        .onEnded { _ in origin = nil })
            }
            .onDisappear { if hovering { NSCursor.pop(); hovering = false } }
            .accessibilityHidden(true)
    }
}

/// Only this small view observes pointer readouts.
struct HoverReadout: View {
    @ObservedObject var hover: HoverState
    let fallback: String
    var body: some View {
        Text(hover.text ?? fallback).lineLimit(1).truncationMode(.middle)
    }
}

extension RecordSummary {
    var deletedSortKey: String { deletedAt ?? "" }
    var topologySortKey: String { topology.rawValue }
}

enum DisplayDate {
    private static let parser = ISO8601DateFormatter()
    static func short(_ iso: String) -> String {
        guard !iso.isEmpty else { return "—" }
        return parser.date(from: iso).map { $0.formatted(date: .abbreviated, time: .shortened) } ?? iso
    }
}
