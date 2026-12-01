import Foundation

/// Bulk Rename name generation. Pure: the preview and Apply use the same rows, and
/// Apply changes names only (through one `applyPlacements` call).
public enum BulkRename {
    public enum Mode: Equatable, Sendable {
        case replace(find: String, with: String, caseSensitive: Bool)
        case affix(prefix: String, suffix: String)
        /// Base name followed by a counter, zero-padded to at least `digits`.
        case number(base: String, start: Int, digits: Int)
    }
    public struct Row: Identifiable, Equatable, Sendable {
        public let id: String
        public let old: String
        /// Trimmed, as the repository stores names.
        public let new: String
        /// Why the new name cannot be used; nil when it can.
        public let problem: String?
        public var changed: Bool { old != new }
    }
    public static let maximumDigits = 8

    /// One row per record, in the given (display) order; numbering follows that order.
    public static func preview(_ records: [(id: String, name: String)], mode: Mode) -> [Row] {
        records.enumerated().map { index, record in
            let raw: String
            switch mode {
            case .replace(let find, let replacement, let caseSensitive):
                raw = find.isEmpty ? record.name : record.name.replacingOccurrences(of: find, with: replacement, options: caseSensitive ? [] : .caseInsensitive)
            case .affix(let prefix, let suffix): raw = prefix + record.name + suffix
            case .number(let base, let start, let digits):
                let (value, overflow) = start.addingReportingOverflow(index)
                guard !overflow else {
                    return Row(id: record.id, old: record.name, new: record.name, problem: "Number exceeds the supported integer range")
                }
                raw = base + number(value, digits: digits)
            }
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return Row(id: record.id, old: record.name, new: name, problem: problem(name))
        }
    }

    static func number(_ value: Int, digits: Int) -> String {
        let text = String(value.magnitude)
        let padded = String(repeating: "0", count: max(0, min(max(0, digits), maximumDigits) - text.count)) + text
        return value < 0 ? "-" + padded : padded
    }

    /// The repository's name rule: nonempty and free of control characters.
    public static func problem(_ name: String) -> String? {
        if name.isEmpty { return "Empty name" }
        if name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { return "Contains a control character" }
        return nil
    }

    /// Before/after placements for the rows that change, checked against the current
    /// placements so a name edited since the preview is never overwritten.
    public static func placements(for rows: [Row], current: [RecordPlacement]) throws -> (before: [RecordPlacement], after: [RecordPlacement]) {
        let byID = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var before = [RecordPlacement](), after = [RecordPlacement]()
        for row in rows {
            if let problem = row.problem { throw SeqDeckError.message("“\(row.old)” cannot be renamed: \(problem.lowercased()). Nothing was renamed.") }
            guard row.changed else { continue }
            guard let placement = byID[row.id], placement.name == row.old else {
                throw SeqDeckError.message("Some names changed since the preview. Review the preview and apply again; nothing was renamed.")
            }
            var target = placement
            target.name = row.new
            before.append(placement); after.append(target)
        }
        return (before, after)
    }
}

extension LibraryChange {
    public static func renameTitle(_ count: Int) -> String { count == 1 ? "Rename" : "Rename \(count.formatted()) Sequences" }
    public static func moveTitle(_ count: Int) -> String { count == 1 ? "Move Sequence" : "Move \(count.formatted()) Sequences" }
    public static let trashTitle = "Move to Trash", restoreTitle = "Restore from Trash"
    public static let renameFolderTitle = "Rename Folder", moveFolderTitle = "Move Folder"
}

/// Session-only structured library filters. Each one narrows the listing.
public struct LibraryFilters: Equatable, Sendable {
    public enum Modified: String, CaseIterable, Identifiable, Sendable {
        case any = "Any Time", today = "Today", week = "Last 7 Days", month = "Last 30 Days"
        public var id: String { rawValue }
    }
    public var topology: Topology?
    public var minimumLength: Int?
    public var maximumLength: Int?
    public var featureType: String?
    public var modified = Modified.any
    public init(topology: Topology? = nil, minimumLength: Int? = nil, maximumLength: Int? = nil, featureType: String? = nil, modified: Modified = .any) {
        self.topology = topology; self.minimumLength = minimumLength; self.maximumLength = maximumLength
        self.featureType = featureType; self.modified = modified
    }
    public var isActive: Bool { self != LibraryFilters() }
    /// A minimum above the maximum can match nothing.
    public var lengthConflict: Bool { (minimumLength ?? 0) > (maximumLength ?? .max) }

    public func apply(to query: inout LibraryQuery, now: Date = Date(), calendar: Calendar = .current) {
        query.topology = topology
        query.minimumLength = minimumLength
        query.maximumLength = maximumLength
        query.featureType = featureType
        switch modified {
        case .any: query.modifiedSince = nil
        case .today: query.modifiedSince = calendar.startOfDay(for: now)
        case .week: query.modifiedSince = now.addingTimeInterval(-7 * 86_400)
        case .month: query.modifiedSince = now.addingTimeInterval(-30 * 86_400)
        }
    }

    /// Short descriptions of the active filters, for the filter bar.
    public var summary: [String] {
        var parts = [String]()
        if let topology { parts.append(topology == .unknown ? "Unknown topology" : topology.rawValue.capitalized) }
        switch (minimumLength, maximumLength) {
        case let (low?, high?): parts.append("\(low.formatted())–\(high.formatted()) bp")
        case let (low?, nil): parts.append("≥ \(low.formatted()) bp")
        case let (nil, high?): parts.append("≤ \(high.formatted()) bp")
        case (nil, nil): break
        }
        if let featureType { parts.append("Has \(featureType)") }
        switch modified {
        case .any: break
        case .today: parts.append("Modified today")
        case .week: parts.append("Modified in the last 7 days")
        case .month: parts.append("Modified in the last 30 days")
        }
        return parts
    }
}

/// Session Undo/Redo for library changes. A shared monotonic clock also stamps the
/// annotation actions taken in this session, so ⌘Z reaches whichever of the library
/// journal and the active record's annotation history acted most recently. Pure.
public struct LibraryUndoJournal: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let change: LibraryChange
        public let stamp: Int
    }
    public enum Step: Sendable { case new, undo, redo }
    public enum Target: Equatable, Sendable { case annotation, library(LibraryChange) }
    public static let limit = 100
    public private(set) var undoEntries: [Entry] = []
    public private(set) var redoEntries: [Entry] = []
    private var clock = 0
    private var lastLibraryAction = 0
    /// Stamps mirroring each record's annotation Undo and Redo stacks (top last).
    private var annotationUndo: [String: [Int]] = [:]
    private var annotationRedo: [String: [Int]] = [:]
    public init() {}

    private mutating func tick() -> Int { clock += 1; return clock }

    /// A new library action. Like any new action, it ends Redo.
    public mutating func record(_ change: LibraryChange) {
        let stamp = tick()
        undoEntries.append(Entry(change: change, stamp: stamp))
        if undoEntries.count > Self.limit { undoEntries.removeFirst(undoEntries.count - Self.limit) }
        redoEntries = []
        lastLibraryAction = stamp
    }

    /// A committed annotation action on one record: a save, delete or commit (`new`), or its Undo or Redo.
    public mutating func noteAnnotation(recordID: String, _ step: Step) {
        let stamp = tick()
        switch step {
        case .new:
            annotationUndo[recordID, default: []].append(stamp)
            annotationRedo[recordID] = nil
            redoEntries = []
        case .undo:
            _ = annotationUndo[recordID]?.popLast()
            annotationRedo[recordID, default: []].append(stamp)
        case .redo:
            _ = annotationRedo[recordID]?.popLast()
            annotationUndo[recordID, default: []].append(stamp)
        }
    }

    /// What ⌘Z (or ⇧⌘Z with `redo`) acts on. `annotationAvailable` says whether the active
    /// record's repository history has an entry in that direction. An annotation entry
    /// this session did not stamp counts as older than every library change.
    public func target(redo: Bool, activeRecordID: String?, annotationAvailable: Bool) -> Target? {
        let library = redo ? redoEntries.last : undoEntries.last
        var annotation: Int?
        if annotationAvailable, let id = activeRecordID {
            let stamp = (redo ? annotationRedo[id] : annotationUndo[id])?.last
            // A newer library action ends an older annotation Redo, as any new action does.
            if !redo || stamp.map({ $0 > lastLibraryAction }) ?? true { annotation = stamp ?? 0 }
        }
        switch (annotation, library) {
        case let (stamp?, entry?): return stamp > entry.stamp ? .annotation : .library(entry.change)
        case (_?, nil): return .annotation
        case let (nil, entry?): return .library(entry.change)
        case (nil, nil): return nil
        }
    }

    /// After a successful library Undo (or Redo), moves that entry to the other stack.
    public mutating func complete(_ change: LibraryChange, redo: Bool) {
        guard (redo ? redoEntries.last : undoEntries.last)?.change == change else { return }
        if redo { redoEntries.removeLast(); undoEntries.append(Entry(change: change, stamp: tick())) }
        else { undoEntries.removeLast(); redoEntries.append(Entry(change: change, stamp: tick())) }
    }

    /// Drops an entry the repository refused; it can no longer apply.
    public mutating func drop(_ change: LibraryChange, redo: Bool) {
        guard (redo ? redoEntries.last : undoEntries.last)?.change == change else { return }
        if redo { redoEntries.removeLast() } else { undoEntries.removeLast() }
    }

    public mutating func removeAll() { self = LibraryUndoJournal() }
}
