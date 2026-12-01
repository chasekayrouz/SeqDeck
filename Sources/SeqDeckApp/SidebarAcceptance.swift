#if DEBUG
import AppKit
import SeqDeckCore

extension AppModel {
    /// Clicks mounted sidebar rows with window-local mouse events. Other harnesses assign
    /// `location` directly, which cannot catch a row the List itself cannot select.
    func runSidebarAcceptance() async {
        let output = URL(fileURLWithPath: CommandLine.arguments.last!, isDirectory: true)
        var evidence = [String]()
        func require(_ value: Bool, _ message: String) throws { if !value { throw SeqDeckError.message(message) }; evidence.append(message) }
        func descendants(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(descendants) }
        func settle(_ condition: () -> Bool) async {
            for _ in 0..<40 where !condition() { try? await Task.sleep(for: .milliseconds(50)) }
        }
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            guard let repository, try await repository.records().isEmpty, try await repository.folders().isEmpty else {
                throw SeqDeckError.message("Requires an empty isolated library")
            }
            let alpha = try await repository.createFolder(name: "Alpha", parentID: nil)
            let child = try await repository.createFolder(name: "Alpha Child", parentID: alpha)
            let beta = try await repository.createFolder(name: "Beta", parentID: nil)
            await refresh()
            guard let window = nativeWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil }) else {
                throw SeqDeckError.message("No repository window")
            }
            NSApp.activate(ignoringOtherApps: true)
            window.setContentSize(NSSize(width: 1100, height: 720)); window.makeKeyAndOrderFront(nil)
            await settle { self.folders.count == 3 }
            guard let root = window.contentView,
                  let outline = descendants(root).compactMap({ $0 as? NSOutlineView })
                    .filter({ !$0.isHiddenOrHasHiddenAncestor })
                    .min(by: { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }) else {
                throw SeqDeckError.message("No mounted sidebar outline")
            }
            let names = ["all": "All Sequences", "favorites": "Favorites", "root": "Repository Root",
                         AppModel.scratchpadLocation: "Scratchpad", "trash": "Trash",
                         alpha: "folder Alpha", child: "nested folder Alpha Child", beta: "folder Beta"]
            // Map each location to its row through the List binding. Alpha Child expands
            // Alpha, so it is mapped before Beta to keep later rows stable.
            var rows = [String: Int]()
            for target in ["all", "favorites", "root", AppModel.scratchpadLocation, "trash", alpha, child, beta] {
                let previous = outline.selectedRow
                location = target
                await settle { outline.selectedRow >= 0 && outline.selectedRow != previous }
                try await Task.sleep(for: .milliseconds(150))
                guard outline.selectedRow >= 0 else { throw SeqDeckError.message("Sidebar highlights no row for \(names[target]!)") }
                rows[target] = outline.selectedRow
            }
            try require(Set(rows.values).count == rows.count, "Sidebar highlights a distinct row for every location and folder")
            location = "all"
            await settle { outline.selectedRow == rows["all"] }
            // Synthetic events do not reliably drive SwiftUI's hosted label content, so each
            // click lands on the row's trailing edge, which the List's outline view owns.
            func click(_ target: String) async throws {
                try await Task.sleep(for: .milliseconds(300))
                let rect = outline.rect(ofRow: rows[target]!)
                let point = outline.convert(NSPoint(x: rect.maxX - 6, y: rect.midY), to: nil)
                let hit = window.contentView?.superview?.hitTest(point)
                guard let hit, hit === outline || hit.isDescendant(of: outline), !"\(type(of: hit))".hasPrefix("CellHosting") else {
                    throw SeqDeckError.message("Click point for \(names[target]!) is not on the List's own row area")
                }
                for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                    guard let event = NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [],
                                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                         context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else {
                        throw SeqDeckError.message("No pointer event")
                    }
                    NSApp.postEvent(event, atStart: false)
                }
                await settle { self.location == target }
                try require(location == target && outline.selectedRow == rows[target], "Clicking \(names[target]!) selects it")
            }
            for target in [alpha, beta, child, "all", alpha, "favorites", beta, "root", child,
                           AppModel.scratchpadLocation, alpha, "trash", "all"] {
                try await click(target)
            }
            try captureAnnotation(window, to: output.appendingPathComponent("Sidebar.png"))
            try Data(("PASS: native sidebar clicks\n" + evidence.joined(separator: "\n") + "\n").utf8)
                .write(to: output.appendingPathComponent("result.txt"))
        } catch {
            try? Data(("FAIL: \(error.localizedDescription)\n" + evidence.joined(separator: "\n") + "\n").utf8)
                .write(to: output.appendingPathComponent("result.txt"))
        }
        NSApp.terminate(nil)
    }
}
#endif
